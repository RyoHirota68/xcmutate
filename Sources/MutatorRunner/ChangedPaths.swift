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
    public static let options = ["-c", "core.quotePath=false", "-c", "color.ui=false"]

    /// The arguments of `git` (run in the root) for the tracked files that changed between `from` and `to`, or
    /// between `from` and the working tree (staged and unstaged changes) when `to` is nil. A deleted file is listed;
    /// renames count as a deletion and an addition.
    public static func trackedArguments(from: String, to: String?) -> [String] {
        options + ["diff", "--name-only", "-z", "--no-renames", "--relative", from] + (to.map { [$0] } ?? []) + ["--", "."]
    }

    /// The arguments of `git` (run in the root) for the files below the root that git does not track and does not ignore.
    public static let untrackedArguments = options + ["ls-files", "-z", "--others", "--exclude-standard", "--", "."]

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

    /// A pathspec that names exactly this path below the root (no glob characters), for `git ls-tree` run in the root.
    public static func literal(_ path: String) -> String {
        ":(literal)" + path
    }

    /// The files changed since `commit` in the working tree below `root` (tracked or new), or git's message when a
    /// listing fails. Runs inside a run: `stop` interrupts it.
    static func list(since commit: String, through end: String? = nil, root: String, interruptedBy stop: RunStop?) -> Result<[String], ListingFailure> {
        var listings: [[String]] = []
        if let end {
            listings = [trackedArguments(from: commit, to: end), trackedArguments(from: end, to: nil)]
        } else {
            listings = [trackedArguments(from: commit, to: nil)]
        }
        listings.append(untrackedArguments)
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

    struct ListingFailure: Error {
        /// What git wrote to standard error (may be empty).
        var said: String
    }
}
