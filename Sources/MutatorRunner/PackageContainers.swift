import Foundation

/// The workspaces and projects at the top of a package directory. xcodebuild has no option that names a package: run
/// in a directory without `-workspace` or `-project`, it builds the `.xcworkspace` or `.xcodeproj` that it finds there
/// and builds `Package.swift` only when there is none. For `--package`, the tool builds in a copy of the project and
/// removes them from that copy, so that xcodebuild builds the package that was named.
public enum PackageContainers {
    /// The names of the `.xcworkspace` and `.xcodeproj` entries at the top of `directory`, sorted.
    public static func beside(in directory: URL) -> [String] {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return items.filter { $0.hasSuffix(".xcworkspace") || $0.hasSuffix(".xcodeproj") }.sorted()
    }

    /// Removes the `.xcworkspace` and `.xcodeproj` entries at the top of `directory` and returns their names. Nothing
    /// is removed when `directory` is not inside `copy`, the tool's own copy (compared in canonical form, so that a path
    /// that leaves the copy through a symbolic link or names a directory outside it is never touched), or when it has
    /// no `Package.swift`: then xcodebuild would find no package to build either way, and its own message says so.
    @discardableResult
    public static func remove(in directory: URL, insideCopy copy: URL) throws -> [String] {
        let canonical = CanonicalPath.of(directory)
        let top = CanonicalPath.of(copy)
        guard canonical == top || canonical.hasPrefix(top + "/") else { return [] }
        let directory = URL(fileURLWithPath: canonical)
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) else { return [] }
        let names = beside(in: directory)
        for name in names { try FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
        return names
    }
}
