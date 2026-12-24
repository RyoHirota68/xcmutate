#!/usr/bin/python3
"""Runs scripts/assemble-release.py on fixtures: the complete set, and missing, extra, conflicting and damaged files.

    scripts/verify-assemble-release.py

Each case builds the artifact directories that the build jobs of .github/workflows/release.yml upload (small archives
of the same shape, the .sha256 files and the formula of scripts/make-formula.sh), changes them, runs the script and
checks that it gathers the nine files only from the complete set and otherwise stops with a reason and writes nothing.
Each case prints a line; the last line says how many passed. Exits 1 if one failed. CI runs it (.github/workflows/ci.yml,
job release-publish).
"""

import gzip
import hashlib
import io
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile

REPO_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(REPO_DIR, "scripts", "assemble-release.py")
VERSION = "1.2.3"
OWNER = "owner"
MACOS = f"xcmutate-{VERSION}-macos-universal.tar.gz"
LINUX63 = f"xcmutate-{VERSION}-linux-x86_64-swift6.3.tar.gz"
LINUX64 = f"xcmutate-{VERSION}-linux-x86_64-swift6.4.tar.gz"
PLAIN = f"xcmutate-{VERSION}-linux-x86_64.tar.gz"


def expect(condition, message):
    if not condition:
        raise AssertionError(message)


def make_archive(path, top, executable, extra=None, leave_out=(), link=None):
    """A gzip tar of a directory <top> with xcmutate, LICENSE and THIRD_PARTY_NOTICES.md, as the build jobs pack it."""
    entries = {f"{top}/xcmutate": (executable, 0o755), f"{top}/LICENSE": (b"licence\n", 0o644),
               f"{top}/THIRD_PARTY_NOTICES.md": (b"notices\n", 0o644)}
    entries.update(extra or {})
    with tarfile.open(path, "w:gz") as tar:
        directory = tarfile.TarInfo(top)
        directory.type, directory.mode = tarfile.DIRTYPE, 0o755
        tar.addfile(directory)
        for name, (data, mode) in entries.items():
            if name in leave_out:
                continue
            info = tarfile.TarInfo(name)
            info.size, info.mode = len(data), mode
            tar.addfile(info, io.BytesIO(data))
        if link:
            info = tarfile.TarInfo(link[0])
            info.type, info.linkname = tarfile.SYMTYPE, link[1]
            tar.addfile(info)


def write_sha256(directory, name):
    with open(os.path.join(directory, name), "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    with open(os.path.join(directory, name + ".sha256"), "w") as f:
        f.write(f"{digest}  {name}\n")
    return digest


class Case:
    def __init__(self, root, name):
        self.root = os.path.join(root, name)
        self.inputs = os.path.join(self.root, "inputs")
        self.out = os.path.join(self.root, "out")
        self.macos = os.path.join(self.inputs, "macos-release")
        self.linux63 = os.path.join(self.inputs, "linux-release-6.3")
        self.linux64 = os.path.join(self.inputs, "linux-release-6.4")
        for directory in (self.macos, self.linux63, self.linux64):
            os.makedirs(directory)
        self.archive(self.macos, MACOS, b"macos executable")
        self.formula()
        self.archive(self.linux63, LINUX63, b"linux 6.3 executable")
        self.archive(self.linux63, PLAIN, b"linux 6.3 executable")
        self.archive(self.linux64, LINUX64, b"linux 6.4 executable")
        self.output = ""

    def archive(self, directory, name, executable, **kwargs):
        make_archive(os.path.join(directory, name), name[:-len(".tar.gz")], executable, **kwargs)
        return write_sha256(directory, name)

    def formula(self, owner=OWNER):
        with open(os.path.join(self.macos, MACOS + ".sha256")) as f:
            digest = f.read().split()[0]
        subprocess.run(["bash", os.path.join(REPO_DIR, "scripts", "make-formula.sh"), VERSION, digest, owner,
                        os.path.join(self.macos, "xcmutate.rb")], check=True, stdout=subprocess.DEVNULL)

    def run(self):
        result = subprocess.run([sys.executable, SCRIPT, "--version", VERSION, "--owner", OWNER,
                                 "--inputs", self.inputs, "--out", self.out],
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.output = result.stdout.decode("utf-8", "replace")
        return result.returncode

    def refused(self, reason):
        expect(self.run() == 1, "the script did not stop")
        expect(reason in self.output, f"the output does not say {reason!r}")
        expect(not os.path.exists(self.out) or not os.listdir(self.out), "files were written to the output")


def case_complete(c):
    expect(c.run() == 0, "the complete set was refused")
    names = sorted(os.listdir(c.out))
    expected = sorted([MACOS, LINUX63, LINUX64, PLAIN, *(n + ".sha256" for n in (MACOS, LINUX63, LINUX64, PLAIN)),
                       "xcmutate.rb"])
    expect(names == expected, f"the output holds {names}")
    for name, directory in ((MACOS, c.macos), (LINUX64, c.linux64), ("xcmutate.rb", c.macos)):
        with open(os.path.join(c.out, name), "rb") as a, open(os.path.join(directory, name), "rb") as b:
            expect(a.read() == b.read(), f"{name} was changed on the way")
    return "the four archives, their .sha256 files and the formula: all nine are gathered"


def case_missing_linux_archive(c):
    os.remove(os.path.join(c.linux64, LINUX64))
    c.refused(f"linux-release-6.4/{LINUX64} is missing")
    return "a missing Linux archive stops it"


def case_missing_sha256(c):
    os.remove(os.path.join(c.linux63, PLAIN + ".sha256"))
    c.refused(f"linux-release-6.3/{PLAIN}.sha256 is missing")
    return "a missing .sha256 file stops it"


def case_missing_formula(c):
    os.remove(os.path.join(c.macos, "xcmutate.rb"))
    c.refused("macos-release/xcmutate.rb is missing")
    return "a missing formula stops it"


def case_missing_artifact(c):
    shutil.rmtree(c.linux64)
    c.refused("the artifact linux-release-6.4 is missing")
    return "a missing artifact stops it"


def case_extra_file(c):
    with open(os.path.join(c.linux64, ".hidden"), "w") as f:
        f.write("x")
    c.refused("linux-release-6.4/.hidden is not a file of the release")
    return "a file that is not one of the release stops it"


def case_extra_artifact(c):
    os.makedirs(os.path.join(c.inputs, "linux-release-6.5"))
    c.refused("linux-release-6.5 is not an artifact of the release")
    return "an artifact that is not one of the release stops it"


def case_conflict(c):
    shutil.copyfile(os.path.join(c.linux63, LINUX63), os.path.join(c.linux64, LINUX63))
    c.refused(f"{LINUX63} is in more than one artifact")
    return "the same file in two artifacts stops it"


def case_wrong_version(c):
    os.rename(os.path.join(c.linux64, LINUX64), os.path.join(c.linux64, LINUX64.replace(VERSION, "1.2.4")))
    c.refused(f"linux-release-6.4/{LINUX64} is missing")
    return "an archive of another version stops it"


def case_cut_archive(c):
    path = os.path.join(c.linux63, LINUX63)
    with open(path, "rb") as f:
        data = f.read()
    with open(path, "wb") as f:
        f.write(data[:len(data) // 2])
    write_sha256(c.linux63, LINUX63)   # a .sha256 file made from the damaged file must not save it
    c.refused(f"{LINUX63} cannot be read to the end")
    return "an archive cut in half, with a .sha256 file that matches it, stops it"


def case_not_gzip(c):
    with open(os.path.join(c.linux64, LINUX64), "wb") as f:
        f.write(b"not an archive")
    write_sha256(c.linux64, LINUX64)
    c.refused(f"{LINUX64} cannot be read to the end")
    return "a file that is not a gzip tar stops it"


def case_damaged_stream(c):
    path = os.path.join(c.macos, MACOS)
    with open(path, "rb") as f:
        damaged = bytearray(f.read())
    damaged[len(damaged) // 2] ^= 0xFF
    with open(path, "wb") as f:
        f.write(bytes(damaged))
    write_sha256(c.macos, MACOS)
    c.formula()
    c.refused(f"{MACOS} cannot be read to the end")
    return "a byte changed inside the compressed stream, with a .sha256 file and formula that match it, stops it"


def rewrite(c, directory, name, change):
    """Changes the bytes of an archive, then writes its .sha256 file (and the formula) from the changed file, so that
    only the archive check can see the change."""
    path = os.path.join(directory, name)
    with open(path, "rb") as f:
        data = f.read()
    with open(path, "wb") as f:
        f.write(change(data))
    write_sha256(directory, name)
    if name == MACOS:
        c.formula()


def case_no_gzip_trailer(c):
    rewrite(c, c.linux64, LINUX64, lambda data: data[:-8])
    c.refused(f"{LINUX64} cannot be read to the end")
    return "an archive without the CRC-32 and length at the end of its gzip stream stops it"


def case_bytes_after_stream(c):
    rewrite(c, c.linux63, LINUX63, lambda data: data + b"trailing bytes")
    c.refused(f"{LINUX63} cannot be read to the end")
    return "bytes after the gzip stream stop it"


def case_zeros_after_stream(c):
    # Python's gzip module skips zero padding after the stream; gzip -t and GNU tar do not
    rewrite(c, c.linux64, LINUX64, lambda data: data + bytes(64))
    c.refused(f"{LINUX64} cannot be read to the end")
    return "zero bytes after the gzip stream stop it"


def case_changed_entry_data(c):
    # Stored without compression, so the deflate stream still decodes: only the CRC-32 of the trailer sees the change
    def change(data):
        raw = bytearray(gzip.decompress(data))
        raw[raw.index(b"macos executable")] ^= 0x01
        compressed = bytearray(gzip.compress(bytes(raw), compresslevel=0))
        compressed[-8:-4] = data[-8:-4]   # the CRC-32 of the original contents
        return bytes(compressed)
    rewrite(c, c.macos, MACOS, change)
    c.refused(f"{MACOS} cannot be read to the end")
    return "a changed byte in an entry, with the CRC-32 of the original contents, stops it"


def case_damaged_later_header(c):
    # A header after the first one that does not pass its checksum: tarfile ends the iteration there without an error
    def change(data):
        raw = bytearray(gzip.decompress(data))
        header = raw.index(f"{LINUX63[:-7]}/LICENSE".encode())
        raw[header + 148:header + 156] = b"0000000\0"   # its checksum field
        return gzip.compress(bytes(raw))
    rewrite(c, c.linux63, LINUX63, change)
    c.refused(f"{LINUX63} does not end with the end-of-archive blocks")
    return "a damaged header after the first entry stops it"


def case_wrong_checksum(c):
    with open(os.path.join(c.linux64, LINUX64 + ".sha256"), "w") as f:
        f.write(f"{'0' * 64}  {LINUX64}\n")
    c.refused(f"{LINUX64} has SHA-256")
    return "a .sha256 file that does not match its archive stops it"


def case_checksum_names_other_file(c):
    with open(os.path.join(c.linux63, PLAIN + ".sha256"), "w") as f:
        with open(os.path.join(c.linux63, LINUX63 + ".sha256")) as g:
            f.write(g.read())
    c.refused(f"{PLAIN}.sha256 names {LINUX63}")
    return "a .sha256 file that names another archive stops it"


def case_archive_without_licence(c):
    c.archive(c.linux64, LINUX64, b"linux 6.4 executable",
              leave_out=(f"{LINUX64[:-7]}/LICENSE",))
    c.refused(f"{LINUX64} does not hold {LINUX64[:-7]}/LICENSE")
    return "an archive without LICENSE stops it"


def case_archive_outside_directory(c):
    c.archive(c.linux64, LINUX64, b"linux 6.4 executable", extra={"../evil": (b"x", 0o644)})
    c.refused(f"{LINUX64} holds ../evil, outside the directory")
    return "an archive with an entry outside its directory stops it"


def case_link_entry(c):
    top = LINUX64[:-7]
    c.archive(c.linux64, LINUX64, b"linux 6.4 executable", link=(f"{top}/lib", "/usr/lib"))
    c.refused(f"{top}/lib is neither a regular file nor a directory")
    return "an archive with a symbolic link stops it"


def case_executable_not_executable(c):
    top = LINUX64[:-7]
    c.archive(c.linux64, LINUX64, b"", extra={f"{top}/xcmutate": (b"linux 6.4 executable", 0o644)})
    c.refused(f"{top}/xcmutate is empty or not executable")
    return "an executable without its execute bits stops it"


def case_plain_archive_differs(c):
    c.archive(c.linux63, PLAIN, b"another build")
    c.refused(f"{PLAIN} does not hold the executable of the archive for Swift 6.3")
    return "an archive without a toolchain that holds another build than the one for 6.3 stops it"


def case_formula_of_other_archive(c):
    c.archive(c.macos, MACOS, b"a later macos build")   # the formula still names the first one
    c.refused("xcmutate.rb is not the formula of version")
    return "a formula that names another macOS archive stops it"


def case_formula_of_other_owner(c):
    c.formula(owner="someone-else")
    c.refused("xcmutate.rb is not the formula of version")
    return "a formula for another account stops it"


def case_output_not_empty(c):
    os.makedirs(c.out)
    with open(os.path.join(c.out, "left"), "w") as f:
        f.write("x")
    expect(c.run() == 1, "the script did not stop")
    expect("must be an empty directory" in c.output, "no reason given")
    expect(os.listdir(c.out) == ["left"], "the output was changed")
    return "an output directory that holds files already stops it"


CASES = [case_complete, case_missing_linux_archive, case_missing_sha256, case_missing_formula, case_missing_artifact,
         case_extra_file, case_extra_artifact, case_conflict, case_wrong_version, case_cut_archive, case_not_gzip,
         case_damaged_stream, case_no_gzip_trailer, case_bytes_after_stream, case_zeros_after_stream,
         case_changed_entry_data, case_damaged_later_header, case_wrong_checksum, case_checksum_names_other_file,
         case_archive_without_licence, case_archive_outside_directory, case_link_entry, case_executable_not_executable,
         case_plain_archive_differs, case_formula_of_other_archive, case_formula_of_other_owner, case_output_not_empty]


def main():
    root = tempfile.mkdtemp(prefix="verify-assemble-release.")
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
                print("  " + c.output.replace("\n", "\n  "))
    finally:
        shutil.rmtree(root, ignore_errors=True)
    passed = len(CASES) - failed
    print(f"verify-assemble-release: {passed} of {len(CASES)} cases passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
