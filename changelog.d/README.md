# Changelog entries

Each pull request with a change that a user can notice adds one file here instead of editing `CHANGELOG.md`, so that
two pull requests do not change the same lines. The release collects the files into the new version's section of
[CHANGELOG.md](../CHANGELOG.md) with `scripts/collect-changelog.py` and removes them.

- **Name:** the number of the issue, `210.md`; without an issue, a short name in lower case with hyphens,
  `linux-archive-names.md`.
- **Text:** the entry as it will stand in `CHANGELOG.md`: a heading of [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
  (`### Added`, `### Changed`, `### Deprecated`, `### Removed`, `### Fixed`, `### Security`) and one item (`- ...`)
  under it, on one line. A change that is both new and a fix may have two headings, each with its item.
- **Links** are written as in `CHANGELOG.md`, from the top of the repository: `[usage.md](docs/usage.md#options)`, not
  `../docs/usage.md`. `DocumentationLinkTests` checks them that way.

```markdown
### Fixed

- `init --yes` takes a package's `<name>-Package` scheme ... ([#186](https://github.com/RyoHirota68/xcmutate/issues/186)).
```

`scripts/collect-changelog.py --check` checks the files (`swift test` runs it); on a pull request, CI also fails when
the `## [Unreleased]` section of `CHANGELOG.md` gets a new line. `scripts/collect-changelog.py` alone prints the section
that the next release would get.
