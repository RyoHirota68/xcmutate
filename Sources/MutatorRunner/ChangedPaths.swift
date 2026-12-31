import Foundation

/// The files that git lists as changed or new below a directory, as paths relative to that directory: the paths of
/// `--root`, which the files of a run, an impact map and `test-scope` use. `test-scope` and `--select-tests impact`
/// take the lists from here.
///
/// A plain `git diff --name-only` names every changed file of the repository, relative to its top level, while
/// `git ls-files` names the files below the current directory, relative to it. When the root is a directory below
/// the top level, the two do not mix: a test of the root would look removed, and a file of a sibling directory would
/// count as changed. So every command here is run in the root and limited to it (`--relative`, the pathspec `.`).
/// `-z` keeps a path with a tab, a newline or a quote as it is (`core.quotePath` quotes such paths otherwise).
public enum ChangedPaths {
    /// Configuration that would change the listing otherwise. `diff.relative` needs nothing: `--relative` is given.
    /// `--no-literal-pathspecs`: the pathspec magic below is read also when GIT_LITERAL_PATHSPECS is set.
    public static let options = ["--no-literal-pathspecs", "-c", "core.quotePath=false", "-c", "color.ui=false"]

    /// The arguments of `git` (run in the root) for the tracked files that changed between `from` and `to`, or
    /// between `from` and the working tree (staged and unstaged changes) when `to` is nil. A deleted file is listed;
    /// renames count as a deletion and an addition.
    public static func trackedArguments(from: String, to: String?) -> [String] {
        options + ["diff", "--name-only", "-z", "--no-renames", "--relative", from] + (to.map { [$0] } ?? []) + ["--", "."]
    }

    /// The arguments of `git` (run in the root) for the files below the root that git does not track and does not ignore.
    public static let untrackedArguments = options + ["ls-files", "-z", "--others", "--exclude-standard", "--", "."]

    /// The arguments of `git` (run in the root) for the tracked files outside the root that changed over the same
    /// range as `trackedArguments`, as paths from the top level. Nothing when the root is the top level. `excluding`:
    /// paths from the top level that do not count, such as what the tool itself reads or writes there
    /// (`excluded(_:top:)`).
    public static func outsideTrackedArguments(from: String, to: String?, excluding: [String] = []) -> [String] {
        options + ["diff", "--name-only", "-z", "--no-renames", "--no-relative", from] + (to.map { [$0] } ?? []) + outsidePathspecs(excluding)
    }

    /// The arguments of `git` (run in the root) for the untracked files outside the root, as paths from the top level.
    public static func outsideUntrackedArguments(excluding: [String] = []) -> [String] {
        options + ["ls-files", "-z", "--others", "--exclude-standard", "--full-name"] + outsidePathspecs(excluding)
    }

    static func outsidePathspecs(_ excluding: [String]) -> [String] {
        ["--", ":/", ":(exclude)."] + excluding.map { ":(top,exclude,literal)" + $0 }
    }

    /// The paths among `paths` (absolute) that are inside the repository whose top level is `top`, from the top level:
    /// files and directories of the tool (the impact map, the work directory, the reports), which do not change what
    /// the tests see and must not count as changes outside the root.
    public static func excluded(_ paths: [String], top: String) -> [String] {
        RunSession.pathsInside(top: URL(fileURLWithPath: top), paths)
    }

    /// The files outside the root that can change what the tests of the root see: all but documentation and
    /// `.github/` (`ImpactMap.outsideTheBuild`). A package that the root depends on, or settings above it, are among them.
    public static func thatCount(outside paths: [String]) -> [String] {
        paths.filter { !ImpactMap.outsideTheBuild($0) }
    }

    /// Why a selection from the map cannot be trusted when files outside the root changed.
    public static func outsideReason(_ paths: [String], since commit: String) -> String {
        let named = paths.prefix(5).joined(separator: ", ") + (paths.count > 5 ? " and \(paths.count - 5) more" : "")
        return "files outside the root changed since \(commit.prefix(10)) (\(named)): a package that the root depends on, or settings above it, can change what any test reaches, and the map records files of the root only"
    }

    /// The paths of the outputs of the commands above, without duplicates, sorted.
    public static func decode(_ outputs: [Data]) -> [String] {
        var paths: Set<String> = []
        for output in outputs {
            for part in output.split(separator: 0) where !part.isEmpty {
                paths.insert(String(decoding: part, as: UTF8.self))
            }
        }
        return paths.sorted()
    }

    /// The name of the object of a file at a commit, for `git show` run in the root: `<commit>:<path>` alone would be
    /// read from the top level of the repository, where another file of that name may exist.
    public static func object(_ path: String, at commit: String) -> String {
        "\(commit):./\(path)"
    }

    /// A pathspec that names exactly this path below the root (no glob characters), for `git ls-tree` run in the root
    /// with `--no-literal-pathspecs` (GIT_LITERAL_PATHSPECS would read the magic as part of the path).
    public static func literal(_ path: String) -> String {
        ":(literal)" + path
    }

    /// The files changed since `commit` (and through `end`, then to the working tree) below `root`, relative to it,
    /// and those outside it that count (`thatCount`), from the top level; or git's message when a listing fails.
    /// Runs inside a run: `stop` interrupts it.
    static func list(since commit: String, through end: String? = nil, root: String, ignoring: [String] = [],
                     interruptedBy stop: RunStop?) -> Result<Listing, ListingFailure> {
        let ranges: [(String, String?)] = end.map { [(commit, $0), ($0, nil)] } ?? [(commit, nil)]
        func run(_ listings: [[String]]) -> Result<[String], ListingFailure> {
            var outputs: [Data] = []
            for arguments in listings {
                guard let result = try? Subprocess.captureSeparately(["git", "-C", root] + arguments, timeout: 120, interruptedBy: stop) else {
                    return .failure(ListingFailure(said: ""))
                }
                guard result.status == 0 else { return .failure(ListingFailure(said: result.errors.trimmingCharacters(in: .whitespacesAndNewlines))) }
                outputs.append(result.output)
            }
            return .success(decode(outputs))
        }
        var excluding: [String] = []
        if !ignoring.isEmpty {
            guard let result = try? Subprocess.captureSeparately(["git", "-C", root, "rev-parse", "--show-toplevel"], timeout: 60, interruptedBy: stop) else {
                return .failure(ListingFailure(said: ""))
            }
            guard result.status == 0 else { return .failure(ListingFailure(said: result.errors.trimmingCharacters(in: .whitespacesAndNewlines))) }
            excluding = excluded(ignoring, top: String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return run(ranges.map { trackedArguments(from: $0.0, to: $0.1) } + [untrackedArguments]).flatMap { inside in
            run(ranges.map { outsideTrackedArguments(from: $0.0, to: $0.1, excluding: excluding) } + [outsideUntrackedArguments(excluding: excluding)]).map {
                Listing(inside: inside, outside: thatCount(outside: $0))
            }
        }
    }

    /// `--select-tests impact`: the files below the root changed since the map's commit (committed since, staged,
    /// unstaged, untracked), relative to the root as the map's paths are, and why the map cannot choose the suites:
    /// git could not list the files, or files outside the root changed, of which the map knows nothing.
    /// `ignoring`: the absolute paths of the tool's own files (`excluded(_:top:)`).
    /// `rootPrefix`: the root's path from the top level, ending in `/` (empty at the top level), for
    /// `ImpactMap.selection`.
    static func forImpact(since commit: String, root: String, ignoring: [String] = [],
                          interruptedBy stop: RunStop?) -> (files: [String], rootPrefix: String, problem: String?) {
        func failed(_ said: String) -> (files: [String], rootPrefix: String, problem: String?) {
            ([], "", "git could not list the files changed since \(commit.prefix(10))" + (said.isEmpty ? "" : " (git said: \(said))"))
        }
        guard let prefix = try? Subprocess.captureSeparately(["git", "-C", root, "rev-parse", "--show-prefix"], timeout: 60, interruptedBy: stop) else { return failed("") }
        guard prefix.status == 0 else { return failed(prefix.errors.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let rootPrefix = String(decoding: prefix.output, as: UTF8.self).trimmingCharacters(in: .newlines)
        switch list(since: commit, through: "HEAD", root: root, ignoring: ignoring, interruptedBy: stop) {
        case let .success(listed):
            return (listed.inside, rootPrefix, listed.outside.isEmpty ? nil : outsideReason(listed.outside, since: commit))
        case let .failure(failure):
            return failed(failure.said)
        }
    }

    struct Listing: Equatable {
        /// Relative to the root.
        var inside: [String]
        /// From the top level, without documentation (`thatCount`).
        var outside: [String]
    }

    struct ListingFailure: Error {
        /// What git wrote to standard error (may be empty).
        var said: String
    }
}
