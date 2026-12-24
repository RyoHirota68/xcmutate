import Foundation

/// The files of the work copy after the baseline, to find what a test left there later.
///
/// Tests often write next to their sources or into the current directory (which is the work copy under
/// `--runner swiftpm`) and remove what they wrote when they end. A test process that crashes or is stopped does not
/// remove it, and a test that later finds it there fails without any mutant: every run without mutants fails, and the
/// destination is given up. The work copy belongs to the tool, so what appeared there after the baseline can be
/// removed, putting it back in the state from which the baseline passed. Only paths that are new are removed; a
/// file that existed after the baseline and was changed since is left as it is.
struct WorkCopyLeftovers: Sendable {
    let root: URL
    /// Paths relative to `root`, of files and directories (a link is listed itself, not followed).
    let known: Set<String>
    /// Removes one path (a seam for the tests: a user who is root can remove what a test makes read-only).
    var remove: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }

    static func snapshot(_ root: URL) -> WorkCopyLeftovers {
        WorkCopyLeftovers(root: root, known: Set(paths(under: root)))
    }

    static func paths(under root: URL) -> [String] {
        // The path enumerator does not descend into links to directories
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var paths: [String] = []
        while let path = enumerator.nextObject() as? String { paths.append(path) }
        return paths
    }

    /// The paths that appeared since the snapshot, sorted; a new directory stands for what is in it.
    func appeared() -> [String] {
        let new = Self.paths(under: root).filter { !known.contains($0) }
        let newSet = Set(new)
        return new.filter { path in
            // Left out when a directory above it is new as well
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                if newSet.contains(parent) { return false }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return true
        }.sorted()
    }

    /// Removes what appeared since the snapshot. `removed`: what is gone now; `failed`: what could not be removed.
    func removeAppeared() -> (removed: [String], failed: [String]) {
        var removed: [String] = []
        var failed: [String] = []
        for path in appeared() {
            do {
                try remove(root.appendingPathComponent(path))
                removed.append(path)
            } catch {
                failed.append(path)
            }
        }
        return (removed, failed)
    }

    /// "a, b, c and 4 more" for a message.
    static func describe(_ paths: [String], limit: Int = 5) -> String {
        let shown = paths.prefix(limit).joined(separator: ", ")
        return paths.count > limit ? "\(shown) and \(paths.count - limit) more" : shown
    }
}
