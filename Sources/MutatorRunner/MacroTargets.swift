import Foundation
import MutatorCore

/// Which mutated files belong to a macro target of a Swift package (`.macro(…)` in `Package.swift`).
///
/// The compiler runs a macro target as a plugin of its own, built without the switches' environment, when it expands
/// the macros of the code under test: every mutant of the target is off there. Only a test that calls the macro
/// implementation in the test process (a macro-expansion test such as `assertMacro` or `assertMacroExpansion`) runs
/// the mutated code. The reports mark these files so that their verdicts are read as those of the expansion tests.
public enum MacroTargets {
    /// The files (paths relative to `root`) that lie in the sources of a macro target, with the target's name. A file
    /// belongs to the package of the nearest directory above it, up to `root`, that holds a `Package.swift`; that
    /// manifest and its `Package@swift-….swift` variants are read, not run (`PackageManifest.macroTargets`).
    public static func locate(files: [String], root: URL) -> [String: String] {
        let fm = FileManager.default
        var packageOf: [String: String?] = [:]
        var targetsOf: [String: [Target]] = [:]

        /// The directory (relative to `root`, "" for the root) of the package that holds `directory`.
        func package(containing directory: String) -> String? {
            if let known = packageOf[directory] { return known }
            let found: String?
            if fm.fileExists(atPath: root.appendingPathComponent(directory).appendingPathComponent("Package.swift").path) {
                found = directory
            } else if directory.isEmpty {
                found = nil
            } else {
                found = package(containing: parent(of: directory))
            }
            packageOf[directory] = found
            return found
        }

        func targets(of packageDirectory: String) -> [Target] {
            if let known = targetsOf[packageDirectory] { return known }
            let url = root.appendingPathComponent(packageDirectory)
            let manifests = ((try? fm.contentsOfDirectory(atPath: url.path)) ?? [])
                .filter { $0 == "Package.swift" || ($0.hasPrefix("Package@swift-") && $0.hasSuffix(".swift")) }
                .sorted()
            var result: [Target] = []
            for manifest in manifests {
                guard let source = try? String(contentsOf: url.appendingPathComponent(manifest), encoding: .utf8) else { continue }
                for target in PackageManifest.macroTargets(inManifest: source) {
                    let directories = target.path.map { [$0] } ?? PackageManifest.defaultSourceDirectories.map { "\($0)/\(target.name)" }
                    for directory in directories {
                        let joined = normalized(packageDirectory.isEmpty ? directory : packageDirectory + "/" + directory)
                        func under(_ paths: [String]) -> [String] { paths.map { normalized(joined + "/" + $0) } }
                        let entry = Target(name: target.name, directory: joined, sources: target.sources.map(under), exclude: under(target.exclude))
                        // The same target in another manifest variant is kept once; targets that share a directory and
                        // tell their files apart with `sources:` are all kept
                        if !result.contains(entry) { result.append(entry) }
                    }
                }
            }
            targetsOf[packageDirectory] = result
            return result
        }

        var found: [String: String] = [:]
        for file in files {
            guard let packageDirectory = package(containing: parent(of: file)) else { continue }
            if let target = targets(of: packageDirectory).first(where: { $0.holds(file) }) {
                found[file] = target.name
            }
        }
        return found
    }

    /// A macro target with its paths relative to the root.
    struct Target: Equatable {
        var name: String
        var directory: String
        /// `sources:`: only these files and directories; nil: everything in `directory`.
        var sources: [String]?
        var exclude: [String]

        func holds(_ file: String) -> Bool {
            func within(_ path: String) -> Bool { path.isEmpty || file == path || file.hasPrefix(path + "/") }
            return within(directory) && (sources?.contains(where: within) ?? true) && !exclude.contains(where: within)
        }
    }

    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    /// `./Sources/Macros/` → `Sources/Macros`; `..` takes the component before it away.
    static func normalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == "..", !parts.isEmpty { parts.removeLast() } else { parts.append(part) }
        }
        return parts.joined(separator: "/")
    }

    /// The warning of a run that mutated files of macro targets; nil when it did not.
    static func warning(mutantCount: Int, files: [String: String]) -> RunWarning? {
        guard mutantCount > 0, !files.isEmpty else { return nil }
        let byTarget = Dictionary(grouping: files.keys.sorted(), by: { files[$0]! })
        let list = byTarget.keys.sorted().map { "\($0): \(byTarget[$0]!.joined(separator: ", "))" }.joined(separator: "; ")
        return RunWarning(kind: "macroTarget", message: "\(mutantCount) mutant\(mutantCount == 1 ? " is" : "s are") in files of macro targets (\(list)). The compiler expands the macros of the code under test with a build of these targets in which every mutant is off, so a mutant there takes effect only in tests that run the macro implementation in the test process (macro-expansion tests such as assertMacro or assertMacroExpansion). Their verdicts say whether those tests detect the change, not whether the tests of the code that uses the macros would; and a change whose expansion would not compile is not reported as CompileError. Expansion tests usually run only on the host platform (macOS) and skip themselves on a simulator, where these mutants are then NotReached. See docs/limitations.md.")
    }

    /// The next step for an undetected mutant of a macro target: as for other mutants, with the macro-expansion tests
    /// named as the tests to write (`restricted`: the run's tests were narrowed, which may have left them out).
    static func nextStep(_ status: MutantStatus, infection: MutantResult.Infection? = nil, restricted: Bool = false) -> String {
        if status == .notReached {
            return restricted
                ? "Check the test selection (it may leave out the macro-expansion tests), or add a macro-expansion test (assertMacro, assertMacroExpansion) that reaches this code."
                : "Only macro-expansion tests run this code, and usually only on the host platform (a template's tests skip themselves elsewhere): run them on macOS, or add one (assertMacro, assertMacroExpansion) for the input that reaches it."
        }
        let add = "Add a macro-expansion test (assertMacro, assertMacroExpansion) whose expected expansion differs with this change."
        switch infection {
        case .infected: return "A test input changes this value and no test fails: in the macro-expansion test that runs it, assert on the expansion it leads to, or accept the mutant if no expansion can differ."
        case .notInfected: return "No test input changes this value. " + add
        case nil: return add
        }
    }
}
