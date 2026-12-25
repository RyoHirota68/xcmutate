#!/usr/bin/python3
"""Collects the changelog entries of changelog.d/ into CHANGELOG.md, and checks them.

    scripts/collect-changelog.py                                    # print the next version's section, change nothing
    scripts/collect-changelog.py --check                            # check the files of changelog.d/
    scripts/collect-changelog.py --check --base origin/main         # also: HEAD adds no line to ## [Unreleased]
    scripts/collect-changelog.py --version 0.22.0 --date 2026-12-24 # the release: write the section, remove the files

A pull request adds one file to changelog.d/, named after its issue (`210.md`) or, without an issue, a short name
(`linux-archive-names.md`). Its text is the entry as it will stand in CHANGELOG.md: a heading of Keep a Changelog
(`### Added`, `### Changed`, `### Deprecated`, `### Removed`, `### Fixed`, `### Security`) and one or more items
(`- ...`) under it, more headings with their items if the change needs them. Links are written as in CHANGELOG.md, from
the top of the repository (`docs/usage.md`). changelog.d/README.md says this and is not an entry.

The release (--version) puts the items of the `## [Unreleased]` section of CHANGELOG.md, if there is one, and then those
of the files, by heading in the order above and the files in the order of their names (issue numbers by number, then
other names), into a section `## [<version>] - <date>` above the latest version, and removes the files. --check fails
for a file that is not an entry of that shape, and with --base (a git ref) or --base-file (a copy of CHANGELOG.md) when
the `## [Unreleased]` section of CHANGELOG.md has a line that the base's does not have: entries go into changelog.d/,
so that two pull requests do not change the same lines.
"""

import argparse
import os
import re
import subprocess
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KINDS = ["Added", "Changed", "Deprecated", "Removed", "Fixed", "Security"]
NAME = re.compile(r"^[a-z0-9][a-z0-9-]*\.md$")
UNRELEASED = "## [Unreleased]"
VERSION_HEADING = re.compile(r"^## \[")


class EntryError(Exception):
    pass


def parse_items(lines, where):
    """{kind: [item text]} of lines made of `### <kind>` headings, each with `- ` items under it. An item goes on over
    the lines indented under it; blank lines between items are left out."""
    items, kind, current = {}, None, None
    for number, line in enumerate(lines, start=1):
        if not line.strip():
            current = None
            continue
        if line.startswith("### "):
            kind = line[4:].strip()
            if kind not in KINDS:
                raise EntryError(f"{where}:{number}: \"{line.strip()}\" is not one of {', '.join('### ' + k for k in KINDS)}")
            if kind in items:
                raise EntryError(f"{where}:{number}: a second \"### {kind}\"")
            items[kind], current = [], None
        elif line.startswith("- "):
            if kind is None:
                raise EntryError(f"{where}:{number}: an item before the first heading (### Added, ### Fixed, ...)")
            items[kind].append(line.rstrip())
            current = items[kind]
        elif line.startswith((" ", "\t")) and current:
            current[-1] += "\n" + line.rstrip()
        else:
            raise EntryError(f"{where}:{number}: neither a heading (### Fixed) nor an item (- ...): {line.strip()[:60]}")
    for k, v in items.items():
        if not v:
            raise EntryError(f"{where}: \"### {k}\" has no item")
    return items


def fragment_order(name):
    stem = name[:-3]
    return (0, int(stem), "") if stem.isdigit() else (1, 0, stem)


def fragments(directory):
    """[(name, {kind: [items]})] of the files of the directory, in the order of their names. Raises EntryError."""
    if not os.path.isdir(directory):
        return []
    result, problems = [], []
    for name in sorted(os.listdir(directory)):
        if name == "README.md" or name.startswith("."):   # hidden files: .DS_Store, .gitkeep
            continue
        path = os.path.join(directory, name)
        where = shown(path)
        if not NAME.match(name) or not os.path.isfile(path):
            problems.append(f"{where}: name it <issue number>.md or <short-name>.md (lower case, digits and hyphens)")
            continue
        with open(path, encoding="utf-8") as f:
            text = f.read()
        try:
            items = parse_items(text.splitlines(), where)
        except EntryError as error:
            problems.append(str(error))
            continue
        if not items:
            problems.append(f"{where}: no entry (### Added, ### Changed, ### Fixed ... with items under it)")
            continue
        result.append((name, items))
    if problems:
        raise EntryError("\n".join(problems))
    return sorted(result, key=lambda pair: fragment_order(pair[0]))


def unreleased(text, heading=UNRELEASED):
    """(start, end, lines) of the `## [Unreleased]` section of a changelog (or of the section whose heading starts with
    `heading`): the line numbers (0-based) of its heading and of the next `## ` heading, and the lines between them;
    None when it has none."""
    lines = text.splitlines()
    for start, line in enumerate(lines):
        if line.strip() == heading or (heading != UNRELEASED and line.startswith(heading)):
            end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("## ")), len(lines))
            return start, end, lines[start + 1:end]
    return None


def merged(changelog_text, entries):
    """The lines of the next version's section without its heading: the items of ## [Unreleased], then those of the
    files, under the headings in the order of KINDS."""
    by_kind = {k: [] for k in KINDS}
    section = unreleased(changelog_text)
    if section:
        for kind, items in parse_items(section[2], f"CHANGELOG.md, {UNRELEASED}").items():
            by_kind[kind] += items
    for _, items in entries:
        for kind, found in items.items():
            by_kind[kind] += found
    out = []
    for kind in KINDS:
        if by_kind[kind]:
            out += ["", f"### {kind}", ""] + by_kind[kind]
    return out


def holds(section_text, item):
    """Whether a section holds the item already, all its lines one after another (an entry collected before)."""
    return re.search(r"(?m)^" + re.escape(item) + r"$", section_text) is not None


def collected_again(section_lines, entries):
    """The lines of a version's section (without its heading) with the items of the files added: the section as it
    stands, its prose and headings that are not of Keep a Changelog (0.13.0's "The first public version.", "### What
    it does") included, each item at the end of the items under its heading, and a heading that the section lacks
    before the first heading that comes after it in KINDS, or at the end of the section when there is none. An item
    that the section holds already is not added again."""
    lines = list(section_lines)
    held = "\n".join(lines)
    for kind in reversed(KINDS):
        new = [line for _, items in entries for item in items.get(kind, []) if not holds(held, item)
               for line in item.split("\n")]
        if not new:
            continue
        headings = {line[4:].strip(): i for i, line in reversed(list(enumerate(lines))) if line.startswith("### ")}
        if kind in headings:
            start = headings[kind]
            end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("### ")), len(lines))
            last = max(i for i in range(start, end) if lines[i].strip())
            lines[last + 1:last + 1] = new
            continue
        later = [headings[k] for k in KINDS[KINDS.index(kind) + 1:] if k in headings]
        if later:
            at = min(later)
            lines[at:at] = [f"### {kind}", ""] + new + [""]
        else:
            while lines and not lines[-1].strip():
                lines.pop()
            lines += ["", f"### {kind}", ""] + new + [""]
    return lines


def shown(path):
    """A path as the messages name it: from the top of the repository when it is in it."""
    path = os.path.abspath(path)
    return os.path.relpath(path, REPO) if path.startswith(REPO + os.sep) else path


def show(ref, path):
    result = subprocess.run(["git", "-C", REPO, "show", f"{ref}:{path}"], capture_output=True, text=True)
    if result.returncode != 0:
        raise EntryError(f"git show {ref}:{path}: {result.stderr.strip()}")
    return result.stdout


def added_to_unreleased(base_text, text):
    """The lines of ## [Unreleased] in `text` that the base's section does not have (blank lines left out)."""
    section = unreleased(text)
    if not section:
        return []
    before = unreleased(base_text)
    known = set(before[2]) if before else set()
    return [line for line in section[2] if line.strip() and line not in known]


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--check", action="store_true", help="check the files of changelog.d/")
    parser.add_argument("--base", help="with --check: a git ref whose CHANGELOG.md the ## [Unreleased] section must not"
                                       " add lines to")
    parser.add_argument("--base-file", help="with --check: the same, from a file")
    parser.add_argument("--version", help="write the section of this version and remove the files")
    parser.add_argument("--date", help="the date of the version's tag, YYYY-MM-DD")
    parser.add_argument("--changelog", default=os.path.join(REPO, "CHANGELOG.md"))
    parser.add_argument("--fragments", default=os.path.join(REPO, "changelog.d"))
    args = parser.parse_args()

    with open(args.changelog, encoding="utf-8") as f:
        text = f.read()
    try:
        entries = fragments(args.fragments)
        lines = merged(text, entries)
        if args.check:
            base_text = None
            if args.base_file:
                with open(args.base_file, encoding="utf-8") as f:
                    base_text = f.read()
            elif args.base:
                base_text = show(args.base, "CHANGELOG.md")
            if base_text is not None:
                added = added_to_unreleased(base_text, text)
                if added:
                    raise EntryError(
                        f"CHANGELOG.md: {len(added)} line(s) added to {UNRELEASED}, starting with:\n  {added[0][:100]}\n"
                        "Put the entry into a file of changelog.d/ instead (changelog.d/README.md); the release collects"
                        " them into CHANGELOG.md")
            print(f"collect-changelog: {len(entries)} file(s) in changelog.d, each an entry")
            return 0
    except EntryError as error:
        print(f"collect-changelog: {error}", file=sys.stderr)
        return 1

    if not args.version:
        print("\n".join(["## [<version>] - <date>"] + lines))
        return 0
    if not re.fullmatch(r"\d+\.\d+\.\d+", args.version) or not args.date or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", args.date):
        print("collect-changelog: give --version <x.y.z> and --date <YYYY-MM-DD>", file=sys.stderr)
        return 64
    own = f"## [{args.version}]"
    again = unreleased(text, own)
    if again:
        # Collected again, for the entries of pull requests merged after the release pull request: into the same
        # section
        if text.splitlines()[again[0]].strip() != f"{own} - {args.date}":
            print(f"collect-changelog: CHANGELOG.md has {text.splitlines()[again[0]].strip()}: give its date to collect"
                  " into it again", file=sys.stderr)
            return 1
        if not entries:
            print(f"collect-changelog: no file in changelog.d to add to {own}", file=sys.stderr)
            return 1
    if not lines and not again:
        print("collect-changelog: nothing to release: no entry in changelog.d and none under ## [Unreleased]",
              file=sys.stderr)
        return 1
    all_lines = text.splitlines()
    section = [f"## [{args.version}] - {args.date}"] + lines + [""]
    found = from_unreleased = unreleased(text)
    if again and found:
        print(f"collect-changelog: CHANGELOG.md has both {UNRELEASED} and {own}", file=sys.stderr)
        return 1
    if again:
        section = [all_lines[again[0]]] + collected_again(again[2], entries)
        while not section[-1].strip():
            section.pop()
        if again[1] < len(all_lines):
            section.append("")
    found = again or found
    if found:
        start, end, _ = found
        all_lines[start:end] = section
    else:
        start = next((i for i, line in enumerate(all_lines) if VERSION_HEADING.match(line)), len(all_lines))
        all_lines[start:start] = section
    with open(args.changelog, "w", encoding="utf-8") as f:
        f.write("\n".join(all_lines) + "\n")
    for name, _ in entries:
        os.remove(os.path.join(args.fragments, name))
    print(f"collect-changelog: wrote ## [{args.version}] - {args.date} into {shown(args.changelog)}"
          f" from {len(entries)} file(s) of changelog.d" + (" and ## [Unreleased]" if from_unreleased else "")
          + "; removed those files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
