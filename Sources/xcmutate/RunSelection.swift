import ArgumentParser
import Foundation
import MutatorCore
import MutatorRunner

/// How `run` chooses the files to mutate, before anything is copied or built: the root, the lines that `--since`
/// takes, the default files (tracked by git, minus tests, generated code and `exclude`), a `--package` subdirectory,
/// and the narrowing to the changed files. `run` and `plan` go through these functions, so that a plan counts the
/// files that the run would mutate.
enum RunSelection {
    /// A message for standard error, and the warning that the report records for it (none for those that are only
    /// printed). The callers print and record them in this order.
    struct Note {
        var message: String
        var warning: RunWarning?
    }

    /// The root of a run: `--root` (relative to `cwd`), else the top level of the git repository that holds `cwd`,
    /// else `cwd`.
    static func root(given: String?, cwd: URL) -> URL {
        if let given { return URL(fileURLWithPath: given, relativeTo: cwd).standardizedFileURL }
        if let top = try? GitDiff.git(["rev-parse", "--show-toplevel"], cwd: cwd.path).trimmingCharacters(in: .whitespacesAndNewlines), !top.isEmpty {
            return URL(fileURLWithPath: top).standardizedFileURL
        }
        return cwd.standardizedFileURL
    }

    /// Paths of the command line, relative to the root.
    struct RootPaths {
        var root: URL
        var cwd: URL
        /// The root with its symbolic links resolved, with a trailing slash (the paths of `--since` are compared with it).
        var resolvedRoot: String { root.resolvingSymlinksInPath().path + "/" }

        /// - Parameter mustExist: false for what `--prepare` may create in the work copy (a generated `.xcodeproj`).
        func relative(_ path: String, mustExist: Bool = true) throws -> String {
            let canonicalRoot = Paths.canonical(root) + "/"
            let url = URL(fileURLWithPath: path, relativeTo: cwd).standardizedFileURL
            if mustExist, !FileManager.default.fileExists(atPath: url.path) {
                throw ValidationError("\(path) does not exist (looked for \(url.path); paths are relative to the current directory)")
            }
            // Compared in canonical form: a path that does not exist yet is resolved through its existing parents, so that
            // a root under a symbolic link (/tmp) and a file in it are spelled the same way
            let absolute = Paths.canonical(url)
            if absolute + "/" == canonicalRoot { return "" }
            guard absolute.hasPrefix(canonicalRoot) else {
                throw ValidationError("\(path) is outside the root \(root.path)\(FileManager.default.fileExists(atPath: url.path) ? "" : " (and does not exist)")")
            }
            return String(absolute.dropFirst(canonicalRoot.count))
        }

        /// `--package` with a subdirectory and no `--root`, no file arguments and no `--only`: the directory whose
        /// files are the default targets (nil when the package is the root, or nothing narrows).
        func packageDirectory(package: String?, rootGiven: Bool, filesGiven: Bool, onlyGiven: Bool) throws -> String? {
            guard !rootGiven, !filesGiven, !onlyGiven, let package else { return nil }
            let relative = try relative(package)
            return relative.isEmpty || relative == "." || relative.hasPrefix("/") ? nil : relative
        }
    }

    /// The changed lines of `--since`, per path relative to the root, with the notes for a base without a common commit,
    /// for files that count as changed in every line and for paths of the diff that do not exist.
    static func changedLines(since: String, paths: RootPaths) throws -> (lines: [String: [ClosedRange<Int>]], notes: [Note]) {
        var map: [String: [ClosedRange<Int>]] = [:]
        var notes: [Note] = []
        let rootPath = paths.resolvedRoot
        let changes = try GitDiff.changes(since: since, root: paths.root)
        // Without a fork point the selection may hold more than the branch changed: said, not guessed around
        if changes.noMergeBase {
            let message = "--since \(since): \(since) and HEAD have no common commit in this clone (a shallow clone, or unrelated histories), so the diff is taken against \(since) itself and also holds what changed on \(since) after the branch left it. Fetch the history (`git fetch --unshallow`; with actions/checkout: `fetch-depth: 0`)"
            notes.append(Note(message: message, warning: RunWarning(kind: "sinceNoMergeBase", message: message)))
        }
        for (absolute, ranges) in changes.lines {
            let resolved = URL(fileURLWithPath: absolute).resolvingSymlinksInPath().path
            guard resolved.hasPrefix(rootPath) else { continue }
            let relative = String(resolved.dropFirst(rootPath.count))
            map[relative] = ranges
            if let why = changes.wholeFiles[absolute] {
                let message = "--since \(since): \(relative): \(why)"
                notes.append(Note(message: message, warning: RunWarning(kind: "sinceWholeFile", message: message, file: relative)))
            }
            // A path in the diff that is not a file (and not a deleted one, which has no lines): the diff was not understood
            if !ranges.isEmpty, !FileManager.default.fileExists(atPath: resolved) {
                let message = "--since \(since): the diff names \(relative), which does not exist under \(paths.root.path); its changes are not mutated. Please report the output of `git diff \(since) -- '*.swift' | head`"
                notes.append(Note(message: message, warning: RunWarning(kind: "sinceUnknownPath", message: message, file: relative)))
            }
        }
        return (map, notes)
    }

    /// The default targets: the Swift files that git knows (and untracked ones it does not ignore), minus tests,
    /// generated code and the `exclude` patterns, below `packageDirectory` when one is given. The files left out are
    /// counted and listed (those in the diff only, with `changed`), never dropped silently.
    static func defaultFiles(root: URL, patterns: [String], packageDirectory: String?, changed: [String: [ClosedRange<Int>]]?) throws
        -> (files: [String], excluded: RunReport.Excluded, notes: [Note]) {
        var selection: FileSelector.Selection
        do {
            selection = try WorkCopyFiles.select(root: root, patterns: patterns)
        } catch {
            // Without arguments the files are the ones that git knows: outside a repository there is no such list
            guard (try? GitDiff.git(["-C", root.path, "rev-parse", "--is-inside-work-tree"])) == nil else { throw error }
            throw GitDiff.notInRepository(root.path, "so there is no list of tracked files to choose from. Name the Swift files to mutate as arguments.")
        }
        if let packageDirectory { selection = selection.narrowed(to: packageDirectory) }
        var excluded = RunReport.Excluded()
        var notes: [Note] = []
        let relevant = changed.map { map in selection.excluded.filter { map[$0.file] != nil } } ?? selection.excluded
        for file in relevant { excluded.counts[file.reason, default: 0] += 1 }
        // Test files are not listed one by one, except those outside a directory named like a test target: such a
        // file may be product code that was taken for a test, and must not drop out without its name being said
        let misplaced = Set(relevant.filter { $0.reason == "test-code" && FileSelector.conventionalTestDirectory(of: $0.file) == nil }.map(\.file))
        excluded.files = relevant.filter { $0.reason != "test-code" || misplaced.contains($0.file) }
        if changed == nil {
            for file in misplaced.sorted() {
                let message = "\(file) is not mutated: it imports a test framework (test-code) although it is not in a test directory. If it is product code, add \"!\(file)\" to `exclude` in \(MutatorConfig.defaultName) or pass the file as an argument."
                notes.append(Note(message: message, warning: RunWarning(kind: "excludedTestCode", message: message, file: file)))
            }
        }
        if changed != nil {
            for file in excluded.files {
                let message = "\(file.file) is changed but not mutated (\(file.reason)\(file.detail.map { ": \($0)" } ?? "")). To mutate it, add \"!\(file.file)\" to `exclude` in \(MutatorConfig.defaultName) or pass the file as an argument."
                notes.append(Note(message: message, warning: RunWarning(kind: "excludedChangedFile", message: message, file: file.file)))
            }
        }
        return (selection.included, excluded, notes)
    }

    /// `candidates` narrowed to the files that changed since `since`, with the notes that say why files given or
    /// changed are not mutated: "0 mutants" must not look like "nothing to check" when Swift files did change.
    /// - Parameter filesGiven: whether the candidates are the file arguments (else the default targets).
    static func changedFiles(_ candidates: [String], changed: [String: [ClosedRange<Int>]], since: String, filesGiven: Bool,
                             root: URL, packageDirectory: String?) -> (files: [String], notes: [Note]) {
        let files = candidates.filter { changed[$0] != nil }
        var notes: [Note] = []
        // Files named on the command line that did not change are left out by --since: say so
        if filesGiven, !files.isEmpty, files.count < candidates.count {
            let unchanged = candidates.filter { changed[$0] == nil }
            notes.append(Note(message: "--since \(since): \(unchanged.count) of the \(candidates.count) files given did not change and are not mutated (\(unchanged.prefix(5).joined(separator: ", "))\(unchanged.count > 5 ? ", …" : "")). Without --since, the files given are mutated as a whole."))
        }
        if files.isEmpty {
            let existing = changed.keys.filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
                .filter { file in packageDirectory.map { file.hasPrefix($0 + "/") } ?? true }.sorted()
            if existing.isEmpty {
                notes.append(Note(message: "--since \(since): no Swift file under \(packageDirectory.map { root.appendingPathComponent($0).path } ?? root.path) has changed; there is nothing to mutate."))
            } else {
                let message = "--since \(since): \(existing.count) changed Swift file\(existing.count == 1 ? "" : "s") under the root (\(existing.prefix(5).joined(separator: ", "))\(existing.count > 5 ? ", …" : "")), and none of them is mutated: " + (!filesGiven
                    ? "all are excluded (tests, generated code, `exclude`: see `files not mutated` in the report). To mutate one, pass it as an argument."
                    : "none of them is among the \(candidates.count) files given as arguments (--since narrows the files given to those that changed).")
                notes.append(Note(message: message, warning: RunWarning(kind: "sinceNothingMutated", message: message)))
            }
        }
        return (files, notes)
    }
}
