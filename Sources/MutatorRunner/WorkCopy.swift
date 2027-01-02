#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// A work copy that keeps the user's working tree clean (docs/how-it-works.md).
///
/// Only the files tracked by git and the untracked files that are not ignored (`git ls-files -co --exclude-standard`) are
/// copied, as APFS clones (`clonefile`). `.git`, `.build`, DerivedData and the like are not copied.
/// Uncommitted changes are copied as they are, so tests run against the state of the working tree.
/// Reading and writing source files as they are, byte for byte.
///
/// `String(contentsOf:)` drops a byte order mark, and the instrumented file would be written without it. Here the
/// text keeps it as its first scalar (the parser treats it as trivia), and it is written back.
public enum SourceText {
    public struct NotUTF8: Error, CustomStringConvertible {
        public var path: String
        public var description: String { "\(path) is not valid UTF-8; the compiler does not accept such a file either (convert it, or exclude it)" }
    }

    public static func read(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        // Decoding repairs invalid bytes; the text is the file only if it encodes back to the same bytes
        let text = String(decoding: data, as: UTF8.self)
        guard text.utf8.elementsEqual(data) else { throw NotUTF8(path: url.path) }
        return text
    }

    public static func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
    }
}

/// The paths of a `git ls-files -z` listing as the readers of the tree take them (#651).
public enum GitPathList {
    /// The NUL-separated paths in the order git lists them, each once: in a merge with a conflict git lists a path once
    /// per stage (up to three times, #511). Distinct names stay distinct; nothing is trimmed.
    public static func parse(_ listing: String) -> [String] {
        var seen: Set<String> = []
        return listing.split(separator: "\0").map(String.init).filter { seen.insert($0).inserted }
    }

    /// `paths` (relative to `root`) without those that git does not track inside a work directory of this tool:
    /// the copy of the sources, the journal and the results that a run keeps there are not files of the project,
    /// whichever run they belong to. A file that git tracks stays. `tracked` (the paths that git tracks) is asked only
    /// when a path lies in such a directory.
    public static func withoutUntrackedInWorkDirectories(_ paths: [String], root: URL, tracked: () throws -> Set<String>) rethrows -> [String] {
        let outside = outsideWorkDirectories(paths, root: root)
        guard outside.count < paths.count else { return paths }
        let kept = Set(outside).union(try tracked())
        return paths.filter { kept.contains($0) }
    }

    /// `paths` (relative to `root`) without those inside a work directory of this tool (a directory above them, below
    /// `root`, holds its marker file).
    public static func outsideWorkDirectories(_ paths: [String], root: URL) -> [String] {
        var known: [String: Bool] = [:]
        func isWorkDirectory(_ relative: String) -> Bool {
            if let answer = known[relative] { return answer }
            let answer = WorkDirectoryInfo.read(root.appendingPathComponent(relative))?.tool == ToolInfo.name
            known[relative] = answer
            return answer
        }
        return paths.filter { path in
            var components = path.split(separator: "/").dropLast().map(String.init)
            while !components.isEmpty {
                if isWorkDirectory(components.joined(separator: "/")) { return false }
                components.removeLast()
            }
            return true
        }
    }

    /// Whether `path` is `directory` or inside it, on whole components (`.build/work` holds `.build/work/src/a`, not
    /// `.build/work2/a`). Both are relative to the same root, without a trailing `/`.
    public static func isInside(_ path: String, _ directory: String) -> Bool {
        path == directory || path.hasPrefix(directory + "/")
    }
}

enum WorkCopy {
    /// Why the files of the copy could not be listed: git failed in a repository (or could not tell whether the root
    /// is in one). A walk of the directory would take the files that git ignores, so the copy is not made that way.
    struct ListingFailed: Error, CustomStringConvertible {
        var root: String
        var detail: String
        var description: String { "the files of \(root) could not be listed with git (\(detail)); the copy is not made from a walk of the directory, which would take the files that git ignores" }
    }

    /// - Parameters:
    ///   - excluding: directories that the copy leaves out (the work directory: the copy is made inside it, and its
    ///     journal and results change while a run runs), absolute. One outside `root` changes nothing.
    ///   - outputs: paths relative to `root` that are not copied (the untracked files that the run writes, which
    ///     `--resume` and `--reuse` do not compare either: what is built is what is compared).
    static func create(from root: URL, to destination: URL, excluding: [URL] = [], leavingOut outputs: Set<String> = [], interruptedBy stop: RunStop?) throws -> Int {
        let fm = FileManager.default
        // Listed before anything is deleted: a failure leaves the copy of an earlier run as it is
        let files = try listFiles(root: root, excluding: excluding, interruptedBy: stop)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        var copied = 0
        for relative in files where !outputs.contains(relative) {
            let source = root.appendingPathComponent(relative)
            var isDirectory: ObjCBool = false
            // Skip deleted files and submodule directories
            guard fm.fileExists(atPath: source.path, isDirectory: &isDirectory), !isDirectory.boolValue
                    || (try? fm.destinationOfSymbolicLink(atPath: source.path)) != nil else { continue }
            let target = destination.appendingPathComponent(relative)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Platform.cloneOrCopy(source, to: target)
            copied += 1
        }
        return copied
    }

    /// The directories of `excluding` that are inside `root`, relative to it (symbolic links resolved on both sides).
    static func relativeExclusions(_ excluding: [URL], root: URL) -> [String] {
        let top = CanonicalPath.of(root)
        return excluding.compactMap { directory in
            let path = CanonicalPath.of(directory)
            if path == top { return "" }
            return path.hasPrefix(top == "/" ? "/" : top + "/") ? String(path.dropFirst(top == "/" ? 1 : top.count + 1)) : nil
        }
    }

    /// The files of the copy, relative to `root`: those that git tracks and the untracked ones that it does not ignore
    /// (`git ls-files -co --exclude-standard`), each once, without the directories of `excluding`. Outside a
    /// repository (git says so), every file but those under directories that look like build artifacts.
    /// - Throws: `ListingFailed` when git fails in a repository, or cannot say whether there is one;
    ///   `RunError.interrupted` when the run was stopped meanwhile. Neither falls back to a walk of the directory.
    /// How long the listing of a large tree may take (as `init` waits for its own listing).
    static let listingSeconds: TimeInterval = 1800

    static func failure(_ command: String, _ status: Int32, _ timedOut: Bool, _ errors: String) -> String {
        let said = errors.trimmingCharacters(in: .whitespacesAndNewlines)
        return (timedOut ? "\(command) did not answer within \(Int(listingSeconds)) s" : "\(command) ended with status \(status)") + (said.isEmpty ? "" : ": \(said)")
    }

    static func listFiles(root: URL, excluding: [URL] = [], interruptedBy stop: RunStop?) throws -> [String] {
        let excluded = relativeExclusions(excluding, root: root)
        // The work directory is the root itself: nothing of the root may be copied into it
        guard !excluded.contains("") else { return [] }
        func kept(_ path: String) -> Bool { !excluded.contains { GitPathList.isInside(path, $0) } }
        let listed = try git(["-C", root.path, "ls-files", "-z", "-co", "--exclude-standard"], interruptedBy: stop)
        if listed.status == 0, !listed.timedOut {
            let paths = try GitPathList.withoutUntrackedInWorkDirectories(GitPathList.parse(String(decoding: listed.output, as: UTF8.self)), root: root) {
                let tracked = try git(["-C", root.path, "ls-files", "-z", "-c"], interruptedBy: stop)
                guard tracked.status == 0, !tracked.timedOut else {
                    throw ListingFailed(root: root.path, detail: failure("git ls-files -c", tracked.status, tracked.timedOut, tracked.errors))
                }
                return Set(GitPathList.parse(String(decoding: tracked.output, as: UTF8.self)))
            }
            return paths.filter(kept)
        }
        guard !listed.timedOut, try confirmedOutsideRepository(root, interruptedBy: stop) else {
            throw ListingFailed(root: root.path, detail: failure("git ls-files", listed.status, listed.timedOut, listed.errors))
        }
        // Not under git: everything except directories that look like build artifacts
        var files: [String] = []
        let top = root.standardizedFileURL.path
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        while let url = enumerator?.nextObject() as? URL {
            if WorkDirectoryGuard.buildDirectoryNames.contains(url.lastPathComponent) { enumerator?.skipDescendants(); continue }
            // Outside git every file is untracked: nothing of a work directory of the tool is taken, as in a repository
            if WorkDirectoryInfo.read(url)?.tool == ToolInfo.name { enumerator?.skipDescendants(); continue }
            let relative = String(url.standardizedFileURL.path.dropFirst(top.count + 1))
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            guard kept(relative) else {
                if isDirectory { enumerator?.skipDescendants() }
                continue
            }
            if isDirectory { continue }
            files.append(relative)
        }
        return files
    }

    /// Whether git says that it found no repository at `root` or above it (`fatal: not a git repository (or any of the
    /// parent directories)`, or `(or any parent up to mount point …)`), read in the C locale. Any other failure is not
    /// taken for that: a repository that git refuses, a `.git` file whose `gitdir:` is gone (`not a git repository:
    /// <path>`), a git that cannot run, a time limit.
    static func confirmedOutsideRepository(_ root: URL, interruptedBy stop: RunStop?) throws -> Bool {
        let checked = try git(["-C", root.path, "rev-parse", "--is-inside-work-tree"], environment: ["LC_ALL": "C", "LANGUAGE": "C"], interruptedBy: stop)
        return saysOutsideRepository(status: checked.status, errors: checked.errors)
    }

    /// Whether git's exit status and its words (in the C locale) say that there is no repository (see
    /// `confirmedOutsideRepository`): git dies with 128 then; another status with the same words is not taken for it.
    static func saysOutsideRepository(status: Int32, errors: String) -> Bool {
        status == 128 && errors.contains("not a git repository (or any")
    }

    /// One git command of the listing. A run stopped meanwhile throws `RunError.interrupted`, whatever git's status
    /// (its process was stopped, or it ended first): no answer of a stopped run decides between the listing and a walk.
    static func git(_ arguments: [String], environment: [String: String] = [:], interruptedBy stop: RunStop?) throws
        -> (status: Int32, timedOut: Bool, output: Data, errors: String) {
        let outcome = try Subprocess.captureSeparatelyOutcome(["git"] + arguments, environment: environment, timeout: listingSeconds, interruptedBy: stop)
        if stop?.isStopped == true { throw RunError.interrupted }
        return outcome
    }
}
