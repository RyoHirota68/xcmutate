#!/usr/bin/python3
"""Prepares the files of a release pull request: the version a user types or sees, and the changelog.

    scripts/prepare-release.py --version <x.y.z> --date <YYYY-MM-DD>           # preview: change nothing
    scripts/prepare-release.py --version <x.y.z> --date <YYYY-MM-DD> --write   # write the files, remove the entries
    scripts/prepare-release.py --version <x.y.z> --check                       # check a prepared version

The current version is `ToolInfo.version` in Sources/MutatorRunner/ToolInfo.swift. Only the fields of FIELDS change:
each is a file and a regular expression around the version (a pin of the action, the version of sample output, an
install variable), so a version in other words (a measurement made with an earlier version, a statement about the
releases up to a version) stays as it is. The statements of KEPT are such text that holds the current version; they
are reported as kept. Every other line of the repository's text files (NOT_SCANNED left out: CHANGELOG.md,
changelog.d/, Tests/, Fixtures/, scripts/fixtures/) that names the current version is listed for review, with its path
and line, and not changed. A file of FIELDS in which its expression finds nothing is listed as missing.

The preview validates everything that --write would do and prints it: a unified diff of every file that would change,
the files of changelog.d/ that would be removed, the lines for review, and a draft title and body of the pull request
in the shape of .github/pull_request_template.md, with the release checks of docs/development/releasing.md (step 2)
unticked. It writes nothing. --write writes the same changes; it refuses when a file it would change or remove has
changes that git has not committed, when a field holds a version that is neither the current nor the new one (a stale
pin), and when the input is not valid (the version must be above the current one, or equal to it to prepare it again,
when the fields that still hold the version below it in CHANGELOG.md are changed; the tag v<version> must not exist,
here or on origin; the date must be a date, not before that of the latest version in CHANGELOG.md).
The changelog is staged in a temporary copy with scripts/collect-changelog.py (--changelog, --fragments): the entries
of changelog.d/ go into `## [<version>] - <date>`, and when that section exists already (entries of pull requests
merged after the release pull request) into it, after its items, with an item that it holds already left out. A second
run with the same arguments changes nothing.

--check changes nothing and exits 1 when a field does not hold the version, when a field is missing, when CHANGELOG.md
has no section `## [<version>]` (with --date: of that date), or when changelog.d/ still holds an entry. The lines that
name the previous version (the version below it in CHANGELOG.md) are listed for review without failing.

The script never commits, pushes, tags, opens a pull request or publishes a release. Exit codes: 0 done (or nothing to
do), 1 refused or a check failed, 64 invalid arguments.
"""

import argparse
import datetime
import difflib
import fnmatch
import os
import re
import shutil
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
COLLECTOR = os.path.join(REPO, "scripts", "collect-changelog.py")
TOOL_INFO = "Sources/MutatorRunner/ToolInfo.swift"
V = r"(\d+\.\d+\.\d+)"

# (label, files, expression): each group of the expression is a version that the release changes. Every file must have
# at least one match.
FIELDS = [
    ("ToolInfo.version", [TOOL_INFO], r'public static let version = "' + V + '"'),
    ("the note at the top", ["README.md"], r"This is an early version \(" + V + ";"),
    ("the note at the top", ["README.ja.md"], r"これは初期の版です（" + V + "。"),
    ("sample output", ["README.md", "README.ja.md", "docs/getting-started.md"],
     r"^xcmutate " + V + r": \d+ mutants? \(scope: "),
    ("a pin of the action", ["action.yml", "docs/ci.md", "docs/getting-started.md", "examples/workflows/nightly.yml",
                             "examples/workflows/pull-request.yml", "examples/workflows/swift-package.yml"],
     r"^[ \t]*(?:#[ \t]*)?(?:- )?uses: RyoHirota68/xcmutate@v" + V + r"\b"),
    ("the input version", ["action.yml"], r"a release such as " + V + r" \(its binary is downloaded\)"),
    ("the input version", ["docs/ci.md"], r"A release such as `" + V + "` or `v" + V + "`"),
    ("how the tool gets there", ["docs/ci.md"], r"\(`uses: …@v" + V + "`, or `version: " + V + r"`\)"),
    ("pin the version", ["docs/ci.md"], r"\*\*Pin the version\*\* \(`@v" + V + "`"),
    ("the install variable", ["docs/install.md"], r"^VERSION=" + V + "$"),
    ("the install variable", ["examples/ci-services/bitrise.yml", "examples/ci-services/gitlab-ci.yml"],
     r'XCMUTATE_VERSION: "?' + V + '"?$'),
    ("the release to install", ["examples/ci.sh", "examples/ci-services/xcode-cloud/ci_post_xcodebuild.sh"],
     r"the release to install(?:, | \()for example " + V + r"\)"),
]

# (label, file, expression): statements that hold a version and keep it, whatever the release.
KEPT = [
    ("since when releases carry an attestation", "docs/install.md", r"Releases since " + V + " also carry"),
    ("the releases that are not immutable", "docs/install.md", r"Releases up to " + V + " are not immutable"),
]

# Text files whose lines naming the version are not listed for review: the history of the changelog, the recorded data
# of the tests, and the replays of earlier releases.
NOT_SCANNED = ["CHANGELOG.md", "changelog.d/*", "Tests/*", "Fixtures/*", "scripts/fixtures/*",
               "scripts/verify-prepare-release.py"]

# docs/development/releasing.md, step 2: the checks of the release pull request, for the draft.
RELEASE_CHECKS = [
    "`swift build && swift test`",
    "`scripts/verify-action.sh`",
    "`scripts/verify-time-limit.sh`",
    "`scripts/verify-fixture.sh <UDID> --select-tests reach --shared-process` (every expectation, N of N)",
    "`scripts/make-release.sh`",
]


# False with --local-tags-only (for the tests that run on the repository itself without the network)
REMOTE_TAGS = True


class Refused(Exception):
    pass


def git(root, *args, check=True):
    result = subprocess.run(["git", "-C", root] + list(args), capture_output=True, text=True)
    if check and result.returncode != 0:
        raise Refused(f"git {' '.join(args)}: {result.stderr.strip() or 'failed'}")
    return result


def read(root, path):
    full = os.path.join(root, path)
    if not os.path.isfile(full):
        return None
    with open(full, encoding="utf-8") as f:
        return f.read()


def key(version):
    return tuple(int(part) for part in version.split("."))


def current_version(root):
    text = read(root, TOOL_INFO)
    match = re.search(FIELDS[0][2], text or "", re.M)
    if not match:
        raise Refused(f"{TOOL_INFO}: no `public static let version = \"<x.y.z>\"`")
    return match.group(1)


class Field:
    def __init__(self, label, path, line, start, end, version, kept=False):
        self.label, self.path, self.line, self.start, self.end = label, path, line, start, end
        self.version, self.kept = version, kept


def fields(root):
    """([Field], [(label, path)] missing): every version that a field of FIELDS or KEPT holds, by file and line."""
    found, missing = [], []
    for label, paths, expression in FIELDS:
        for path in paths:
            text = read(root, path)
            matches = list(re.finditer(expression, text or "", re.M))
            if not matches:
                missing.append((label, path))
            for match in matches:
                for group in range(1, (match.lastindex or 0) + 1):
                    line = text.count("\n", 0, match.start(group)) + 1
                    found.append(Field(label, path, line, match.start(group), match.end(group), match.group(group)))
    for label, path, expression in KEPT:
        text = read(root, path) or ""
        for match in re.finditer(expression, text, re.M):
            line = text.count("\n", 0, match.start(1)) + 1
            found.append(Field(label, path, line, match.start(1), match.end(1), match.group(1), kept=True))
    return found, missing


def tracked_text_files(root):
    listed = git(root, "ls-files", "-z", check=False)
    if listed.returncode != 0:   # not a git checkout: every file below the root
        names = []
        for directory, subdirectories, files in os.walk(root):
            subdirectories[:] = [d for d in subdirectories if d not in (".git", ".build")]
            names += [os.path.relpath(os.path.join(directory, f), root) for f in files]
    else:
        names = [n for n in listed.stdout.split("\0") if n]
    for name in sorted(names):
        if any(fnmatch.fnmatch(name, pattern) for pattern in NOT_SCANNED):
            continue
        try:
            with open(os.path.join(root, name), encoding="utf-8") as f:
                yield name, f.read()
        except (UnicodeDecodeError, OSError):
            continue


def review(root, version, known):
    """[(path, line, text)]: the lines that name `version` outside the fields of FIELDS and KEPT."""
    covered = {(f.path, f.start) for f in known}
    pattern = re.compile(r"(?<![\d.])" + re.escape(version) + r"(?![\d])")
    result = []
    for path, text in tracked_text_files(root):
        for match in pattern.finditer(text):
            if (path, match.start()) in covered:
                continue
            line = text.count("\n", 0, match.start()) + 1
            content = text.splitlines()[line - 1].strip()
            if not result or result[-1][:2] != (path, line):
                result.append((path, line, content))
    return result


def changelog_sections(text):
    """[(version, date or None, line number)] of the `## [x.y.z] - date` headings, top to bottom."""
    result = []
    for number, line in enumerate(text.splitlines(), start=1):
        match = re.match(r"^## \[(\d+\.\d+\.\d+)\](?: - (\S+))?", line)
        if match:
            result.append((match.group(1), match.group(2), number))
    return result


def fragment_names(root):
    directory = os.path.join(root, "changelog.d")
    if not os.path.isdir(directory):
        return []
    return sorted(n for n in os.listdir(directory) if n != "README.md" and not n.startswith("."))


def stage_changelog(root, version, date):
    """(new text of CHANGELOG.md, [removed files of changelog.d], message): collect-changelog.py on a temporary copy."""
    text = read(root, "CHANGELOG.md")
    if text is None:
        raise Refused("CHANGELOG.md: not found")
    names = fragment_names(root)
    own = next((s for s in changelog_sections(text) if s[0] == version), None)
    if own and own[1] != date:
        raise Refused(f"CHANGELOG.md:{own[2]}: ## [{version}] is dated {own[1]}; give --date {own[1]} to collect into it,"
                      " or change its date by hand")
    if own and not names:
        return text, [], f"CHANGELOG.md has ## [{version}] - {date}; changelog.d holds no entry to add"
    if not own and not names and not any(line.strip() == "## [Unreleased]" for line in text.splitlines()):
        return text, [], (f"nothing to collect: changelog.d holds no entry and CHANGELOG.md no ## [Unreleased];"
                          f" write ## [{version}] - {date} by hand (--check fails without it)")
    with tempfile.TemporaryDirectory(prefix="prepare-release-") as temp:
        changelog = os.path.join(temp, "CHANGELOG.md")
        fragments = os.path.join(temp, "changelog.d")
        shutil.copyfile(os.path.join(root, "CHANGELOG.md"), changelog)
        source = os.path.join(root, "changelog.d")
        if os.path.isdir(source):
            shutil.copytree(source, fragments)
        else:
            os.mkdir(fragments)
        result = subprocess.run(["/usr/bin/python3", COLLECTOR, "--version", version, "--date", date,
                                 "--changelog", changelog, "--fragments", fragments], capture_output=True, text=True)
        if result.returncode != 0:
            raise Refused((result.stderr or result.stdout).strip())
        with open(changelog, encoding="utf-8") as f:
            staged = f.read()
        left = set(fragment_names(temp))
    removed = [n for n in names if n not in left]
    return staged, removed, result.stdout.strip().replace(changelog, "CHANGELOG.md")


def section_text(text, version):
    lines = text.splitlines()
    for start, line in enumerate(lines):
        if line.startswith(f"## [{version}]"):
            end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("## ")), len(lines))
            return "\n".join(lines[start:end]).strip()
    return ""


def validate(root, version, date, current):
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise Refused(f"--version {version}: give x.y.z")
    if key(version) < key(current):
        raise Refused(f"--version {version} is below the current version {current} ({TOOL_INFO})")
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", date or ""):
        raise Refused(f"--date {date}: give YYYY-MM-DD")
    try:
        datetime.date.fromisoformat(date)
    except ValueError:
        raise Refused(f"--date {date}: not a date")
    tag = git(root, "tag", "--list", f"v{version}", check=False)
    if tag.returncode != 0:
        raise Refused(f"{root}: not a git checkout (the tags and the uncommitted changes are read with git)")
    if tag.stdout.strip():
        raise Refused(f"the tag v{version} exists: a released version is not prepared again; give the next version")
    # A clone that has not fetched the tag: ask the remote too
    if REMOTE_TAGS and git(root, "remote", "get-url", "origin", check=False).returncode == 0:
        remote = git(root, "ls-remote", "--tags", "origin", f"refs/tags/v{version}", check=False)
        if remote.returncode != 0:
            raise Refused(f"could not read the tags of origin to see whether v{version} exists:"
                          f" {remote.stderr.strip()[:200]}")
        if remote.stdout.strip():
            raise Refused(f"the tag v{version} exists on origin: a released version is not prepared again; give the"
                          " next version (and git fetch --tags)")
    text = read(root, "CHANGELOG.md") or ""
    dated = [s for s in changelog_sections(text) if s[0] != version and s[1]
             and re.fullmatch(r"\d{4}-\d{2}-\d{2}", s[1])]
    if dated and dated[0][1] > date:
        raise Refused(f"--date {date} is before {dated[0][1]}, the date of {dated[0][0]} in CHANGELOG.md")


def dirty(root, paths):
    if not paths:
        return []
    status = git(root, "status", "--porcelain", "--untracked-files=all", "--", *paths)
    return [line for line in status.stdout.splitlines() if line.strip()]


def plan(root, version, date):
    """Everything a preview prints and --write does, validated; raises Refused."""
    current = current_version(root)
    validate(root, version, date, current)
    if current == version:
        # ToolInfo.version holds the new version already (a second run, or a change by hand): the fields to change
        # are those that still hold the version before it in CHANGELOG.md
        current = next((s[0] for s in changelog_sections(read(root, "CHANGELOG.md") or "") if key(s[0]) < key(version)),
                       version)
    known, missing = fields(root)
    stale = [f for f in known if not f.kept and f.version not in (current, version)]
    changes = {}
    for f in sorted((f for f in known if not f.kept and f.version == current and current != version),
                    key=lambda f: (f.path, -f.start)):
        text = changes.get(f.path, read(root, f.path))
        changes[f.path] = text[:f.start] + version + text[f.end:]
    staged, removed, message = stage_changelog(root, version, date)
    if staged != read(root, "CHANGELOG.md"):
        changes["CHANGELOG.md"] = staged
    return {
        "current": current, "version": version, "date": date, "known": known, "missing": missing, "stale": stale,
        "changes": changes, "removed": removed, "changelog": message, "staged": staged,
        "review": review(root, current, known) if current != version else [],
    }


def unified(root, changes):
    out = []
    for path in sorted(changes):
        before = read(root, path) or ""
        out += difflib.unified_diff(before.splitlines(keepends=True), changes[path].splitlines(keepends=True),
                                    f"a/{path}", f"b/{path}")
    return "".join(out)


def draft(p):
    version, current = p["version"], p["current"]
    changed = [f for f in p["known"] if not f.kept and f.version == current and current != version]
    by_file = {}
    for f in changed:
        by_file.setdefault(f.path, set()).add(f.label)
    lines = [f"Release {version}", "", "## What this changes", ""]
    if changed:
        lines += [f"The version {current} → {version} in {len(changed)} places:", ""]
        lines += [f"- `{path}`: {', '.join(sorted(labels))}" for path, labels in sorted(by_file.items())]
    else:
        lines += [f"The version fields hold {version} already."]
    kept = [f for f in p["known"] if f.kept]
    if kept:
        lines += ["", "Kept as they are: " + "; ".join(f"`{f.path}:{f.line}` ({f.label}, {f.version})" for f in kept) + "."]
    lines += ["", f"`CHANGELOG.md`: `## [{version}] - {p['date']}`"
              + (f", collected from {len(p['removed'])} files of `changelog.d/`." if p["removed"] else ".")]
    lines += ["", "### For editorial review", ""]
    lines += ["The changelog section, as collected:", "", "```markdown", section_text(p["staged"], version), "```"]
    if p["review"]:
        lines += ["", f"Other lines that name {current}, not changed (historical text, measurements, or a field this"
                      " script does not know):", ""]
        lines += [f"- `{path}:{line}`: {text[:160]}" for path, line, text in p["review"]]
    if p["missing"] or p["stale"]:
        lines += ["", "Fields to fix by hand:", ""]
        lines += [f"- `{path}`: no {label}" for label, path in p["missing"]]
        lines += [f"- `{f.path}:{f.line}`: {f.label} holds {f.version}" for f in p["stale"]]
    lines += ["", "## Why", "", f"Step 1 of [the release procedure](docs/development/releasing.md#steps) for {version}.",
              "", "## How it was checked", "",
              "- [ ] `swift build` and `swift test` pass",
              "- [ ] The checks for this kind of change (docs/development/releasing.md, step 2):"]
    lines += [f"  - [ ] {check}" for check in RELEASE_CHECKS[1:]]
    lines += [f"  - [ ] `scripts/prepare-release.py --version {version} --date {p['date']} --check`",
              "- [ ] Not run, and why:",
              "- [ ] Files that decide whether a change passes: none",
              "", "## Does it change anything for existing users?", "",
              f"The version is {version}; what changed is in its section of `CHANGELOG.md`.",
              "", "## Checklist", "",
              "- [ ] I can explain what this change does and why, whatever tools helped to write it",
              "- [ ] Documentation is updated where behavior, options or output changed (`README.md`, `docs/`)."
              " `README.ja.md` too, or a note here that it still needs the same change",
              "- [ ] A file was added to `changelog.d/` for anything a user can notice (`CHANGELOG.md` itself is not"
              " edited; see `changelog.d/README.md`)",
              "- [ ] No names, paths or identifiers from private projects in code, tests, fixtures, documentation or"
              " commit messages"]
    return "\n".join(lines)


def report(p, out):
    print(f"prepare-release: {p['current']} → {p['version']} ({p['date']})", file=out)
    print(f"  {p['changelog']}", file=out)
    if p["removed"]:
        print(f"  remove {len(p['removed'])} file(s) of changelog.d: {', '.join(p['removed'])}", file=out)
    for label, path in p["missing"]:
        print(f"  missing: {path}: no {label} found", file=out)
    for f in p["stale"]:
        print(f"  stale: {f.path}:{f.line}: {f.label} holds {f.version}, neither {p['current']} nor {p['version']}",
              file=out)
    for f in p["known"]:
        if f.kept:
            print(f"  kept: {f.path}:{f.line}: {f.label} ({f.version})", file=out)
    for path, line, text in p["review"]:
        print(f"  review: {path}:{line}: {text[:160]}", file=out)


def check(root, version, date):
    problems = []
    known, missing = fields(root)
    problems += [f"{path}: no {label} found" for label, path in missing]
    problems += [f"{f.path}:{f.line}: {f.label} holds {f.version}, not {version}"
                 for f in known if not f.kept and f.version != version]
    text = read(root, "CHANGELOG.md") or ""
    sections = changelog_sections(text)
    own = next((s for s in sections if s[0] == version), None)
    if not own:
        problems.append(f"CHANGELOG.md: no ## [{version}] section")
    elif date and own[1] != date:
        problems.append(f"CHANGELOG.md:{own[2]}: ## [{version}] is dated {own[1]}, not {date}")
    problems += [f"changelog.d/{name}: an entry not collected into CHANGELOG.md (scripts/prepare-release.py --version"
                 f" {version} --date <its date> --write)" for name in fragment_names(root)]
    previous = next((s[0] for s in sections if key(s[0]) < key(version)), None)
    for problem in problems:
        print(f"prepare-release: {problem}", file=sys.stderr)
    if previous:
        for path, line, content in review(root, previous, known):
            print(f"  review: {path}:{line}: names {previous}: {content[:160]}")
    if problems:
        print(f"prepare-release: {version} is not prepared ({len(problems)} problem(s))", file=sys.stderr)
        return 1
    print(f"prepare-release: {version} is prepared: {sum(not f.kept for f in known)} fields, CHANGELOG.md"
          f" ## [{version}] - {own[1]}, no entry left in changelog.d")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--version", required=True, help="the version to release, x.y.z")
    parser.add_argument("--date", help="the date of its tag, YYYY-MM-DD")
    parser.add_argument("--write", action="store_true", help="write the files and remove the collected entries")
    parser.add_argument("--check", action="store_true", help="check that the version is prepared; change nothing")
    parser.add_argument("--draft", help="also write the draft title and body of the pull request to this file")
    parser.add_argument("--root", default=REPO, help=argparse.SUPPRESS)
    parser.add_argument("--local-tags-only", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    global REMOTE_TAGS
    REMOTE_TAGS = not args.local_tags_only
    root = os.path.abspath(args.root)
    if args.write and args.check:
        print("prepare-release: give --write or --check, not both", file=sys.stderr)
        return 64
    if args.check:
        if not re.fullmatch(r"\d+\.\d+\.\d+", args.version):
            print(f"prepare-release: --version {args.version}: give x.y.z", file=sys.stderr)
            return 64
        return check(root, args.version, args.date)
    if not args.date:
        print("prepare-release: give --date <YYYY-MM-DD>, the date of the tag", file=sys.stderr)
        return 64
    try:
        p = plan(root, args.version, args.date)
        diff = unified(root, p["changes"])
        text = draft(p)
        if not args.write:
            report(p, sys.stdout)
            print("\n" + (diff or "(no change to any file)\n"))
            print("---- draft of the pull request (title, then body) ----\n" + text)
            if args.draft:
                with open(args.draft, "w", encoding="utf-8") as f:
                    f.write(text + "\n")
            print("\nprepare-release: preview only; nothing was written (--write writes it)")
            return 0
        if p["stale"]:
            raise Refused(f"{len(p['stale'])} field(s) hold a version that is neither {p['current']} nor"
                          f" {p['version']}: fix them by hand first (" + ", ".join(f"{f.path}:{f.line}" for f in p["stale"]) + ")")
        touched = sorted(set(p["changes"]) | {f"changelog.d/{n}" for n in p["removed"]})
        local = dirty(root, touched)
        if local:
            raise Refused("uncommitted changes in files that this would change; commit or stash them first:\n  "
                          + "\n  ".join(local))
        for path, content in p["changes"].items():
            with open(os.path.join(root, path), "w", encoding="utf-8") as f:
                f.write(content)
        for name in p["removed"]:
            os.remove(os.path.join(root, "changelog.d", name))
    except Refused as error:
        print(f"prepare-release: {error}", file=sys.stderr)
        return 1
    report(p, sys.stdout)
    print("\n---- draft of the pull request (title, then body) ----\n" + text + "\n")
    if args.draft:
        with open(args.draft, "w", encoding="utf-8") as f:
            f.write(text + "\n")
    print(f"prepare-release: wrote {len(p['changes'])} file(s), removed {len(p['removed'])} file(s) of changelog.d"
          if p["changes"] or p["removed"] else "prepare-release: nothing to change")
    print("Nothing was committed, pushed or tagged. Read `git diff`, edit the changelog's wording if needed, and"
          f" check with: scripts/prepare-release.py --version {args.version} --date {args.date} --check")
    return 0


if __name__ == "__main__":
    sys.exit(main())
