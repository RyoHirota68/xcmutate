import Foundation
import MutatorCore

/// `test-scope` (experimental): for a change that adds or edits tests, the tests it touches and the production files
/// whose mutants those tests could detect, so that a run can look at production code that the change did not edit.
///
/// Nothing here decides a verdict. It chooses files and tests for `run`, whose own baseline and runs give every
/// result. What it can get wrong is the scope: a file left out is reported as left out, never as tested.
public enum TestScope {
    /// What a changed test file holds, as far as the selection goes.
    public struct TestFile: Codable, Sendable, Equatable {
        public var path: String
        /// The test target that the file belongs to, or nil when it cannot be told from the path.
        public var target: String?
        /// Types that hold tests in the file: `@Suite` types, types with `@Test` functions, classes and extensions
        /// with methods named `test…`.
        public var suites: [String]
        /// `@Test` functions outside any type.
        public var topLevelTests: [String]
        /// The file declares no tests: a helper that any test of its target may use.
        public var helper: Bool
        /// The file was removed: its tests are gone.
        public var removed: Bool
        /// Suites and top-level `@Test` functions that the file declared at the merge base and no longer declares
        /// (all of them for a removed file): a selection from the current file cannot name what they detected.
        /// Empty for a file that did not exist at the merge base; nil when its version there could not be read (or
        /// there is no merge base: tests given with --test only).
        public var removedTests: [String]?
        /// Declarations at file level that other files can use (`TestDeclarations.sharedDeclarations`): a change of
        /// the file can change tests that it does not declare.
        public var sharedDeclarations: [String] = []
        /// Its test types that are classes without `final`, which other files may subclass.
        public var openTestClasses: [String] = []
    }

    /// A changed test file's contents at the merge base.
    public enum BaseVersion: Sendable, Equatable {
        /// Not known: no merge base, or git could not read the file there.
        case unknown
        /// The file did not exist at the merge base.
        case absent
        case source(String)
    }

    /// Where the production files came from.
    public enum Basis: String, Codable, Sendable {
        /// The impact map named the files that the selected suites ran.
        case map
        /// The map could not be used for every selected test: every file that a run of whole files would mutate.
        case fallback
    }

    public struct Plan: Codable, Sendable, Equatable {
        public var testFiles: [TestFile]
        /// `-only-testing:` identifiers for `run --only-testing`.
        public var tests: [String]
        /// Production files for `run` (relative to the root).
        public var files: [String]
        public var basis: Basis
        /// Why the fallback was used, one line per reason.
        public var fallbackReasons: [String]
        /// Production files in the scope for a reason other than the map's suites, with the reason.
        public var addedFiles: [String: String]
        /// What the scope may leave out, said instead of guessed.
        public var omissions: [String]
        /// With explicit tests: tests that git found in changed files but that were not given, and given tests that
        /// no changed file declares.
        public var notGiven: [String]?
        public var notChanged: [String]?
    }

    /// The test target of a test file: given, the directory after `Tests/` (SwiftPM), or the nearest directory whose
    /// name ends in `Tests` (an Xcode test target's folder).
    static func target(of path: String, given: String?) -> String? {
        if let given { return given }
        let directories = path.split(separator: "/").dropLast().map(String.init)
        if let index = directories.firstIndex(of: "Tests"), index + 1 < directories.count { return directories[index + 1] }
        return directories.last { $0.hasSuffix("Tests") && $0 != "Tests" }
    }

    /// Whether a path is a test file by the rules that `run` uses to leave test files out.
    public static func isTestPath(_ path: String) -> Bool { TestSelector.isTestPath(path) }

    /// Reads one changed test file, and with its version at the merge base, what it no longer declares.
    public static func testFile(path: String, source: String?, target given: String?, atBase: BaseVersion = .unknown) -> TestFile {
        let target = target(of: path, given: given)
        let removedTests: [String]?
        // What the merge base's version offered other files and this one no longer does: a removed helper changes
        // the tests that used it as much as a changed one
        var sharedBefore: [String] = []
        var openBefore: Set<String> = []
        switch atBase {
        case .unknown:
            removedTests = nil
        case .absent:
            removedTests = []
        case .source(let old):
            let before = TestDeclarations.scan(source: old)
            let now = source.map { TestDeclarations.scan(source: $0) }
            removedTests = (before.testTypes.subtracting(now?.testTypes ?? []).sorted()
                            + before.topLevelTests.subtracting(now?.topLevelTests ?? []).sorted().map { "\($0)()" })
            sharedBefore = before.sharedDeclarations.filter { !(now?.sharedDeclarations ?? []).contains($0) }
                .map { "\($0) at the merge base" }
            openBefore = before.openTestClasses
        }
        guard let source else {
            return TestFile(path: path, target: target, suites: [], topLevelTests: [], helper: false, removed: true, removedTests: removedTests)
        }
        let declarations = TestDeclarations.scan(source: source)
        guard declarations.declaresTests else {
            return TestFile(path: path, target: target, suites: [], topLevelTests: [], helper: true, removed: false, removedTests: removedTests,
                            sharedDeclarations: declarations.sharedDeclarations + sharedBefore, openTestClasses: openBefore.sorted())
        }
        let suites = declarations.testTypes.sorted()
        return TestFile(path: path, target: target, suites: suites, topLevelTests: declarations.topLevelTests.sorted(), helper: false, removed: false,
                        removedTests: removedTests, sharedDeclarations: declarations.sharedDeclarations + sharedBefore,
                        openTestClasses: declarations.openTestClasses.union(openBefore).sorted())
    }

    /// The identifiers that select the tests of changed test files: `Target/Suite` per suite, `Target/function()`
    /// per top-level `@Test` function, and the whole target for a helper.
    static func identifiers(of file: TestFile) -> [String] {
        guard let target = file.target, !file.removed else { return [] }
        if file.helper { return [target] }
        return file.suites.map { "\(target)/\($0)" } + file.topLevelTests.map { "\(target)/\($0)()" }
    }

    /// - Parameters:
    ///   - changedTests: the changed test files, read with `testFile`.
    ///   - changedProduction: production Swift files changed in the same range (relative to the root).
    ///   - explicitTests: `--test` identifiers; when given they are the selection, and git's are compared with them.
    ///   - map: the impact map, or nil with the reason in `mapProblem`.
    ///   - changedSinceMap: production files changed since the map's commit (their entries may be out of date).
    ///   - allFiles: every production file that a run of whole files would mutate: the bound of the fallback.
    public static func plan(changedTests: [TestFile], changedProduction: [String], explicitTests: [String],
                            map: ImpactMap?, mapProblem: String?, changedSinceMap: [String], allFiles: [String],
                            changedOutside: [String] = []) -> Plan {
        let found = Array(Set(changedTests.flatMap(identifiers))).sorted()
        let tests = explicitTests.isEmpty ? found : Array(Set(explicitTests)).sorted()
        var fallback: [String] = []
        var omissions: [String] = []
        var added: [String: String] = [:]

        for file in changedTests {
            if file.removed { omissions.append("\(file.path) was removed: what its tests detected is no longer checked, and nothing here says what that was"); continue }
            if let gone = file.removedTests, !gone.isEmpty {
                omissions.append("\(file.path) no longer declares \(gone.joined(separator: ", ")), which it declared at the merge base: what those tests detected is not selected here")
            }
            if file.target == nil { fallback.append("\(file.path): its test target cannot be told from the path (give --test-target)") }
            if file.helper { fallback.append("\(file.path) declares no tests: any test of \(file.target ?? "its target") may use it, so the whole target runs") }
        }
        if let mapProblem { fallback.append(mapProblem) }
        // Files outside the root that changed (`ChangedPaths.outsideReason`): neither the map nor the changed tests
        // say what they change for the tests of the root
        fallback += changedOutside
        if tests.isEmpty { fallback.append("no test was found in the changed files: run would use all tests") }

        var chosen: Set<String> = []
        if let map {
            // A suite named by a test identifier: `Target/Suite`, also for `Target/Suite/test()`
            for test in tests {
                let parts = test.split(separator: "/").map(String.init)
                if parts.count == 1 { fallback.append("\(test) is a whole test target: the map does not narrow it"); continue }
                if parts.count == 2, parts[1].hasSuffix("()") {
                    fallback.append("\(test) is a @Test function outside a type: the map records suites, not such functions")
                    continue
                }
                let suite = parts[0] + "/" + parts[1]
                guard map.suites.contains(suite) else {
                    fallback.append("\(suite) is not in the map (a suite added after the map was made, or one the map's run could not name)")
                    continue
                }
                for (file, suites) in map.files where suites.contains(suite) { chosen.insert(file) }
            }
            // What the map cannot attribute is in the scope whatever the tests
            for (file, suites) in map.files where suites.contains(ImpactMap.everything) {
                chosen.insert(file)
                added[file] = "the map's run could not name the suites that reach it, or its code runs outside the tests"
            }
            for file in allFiles where map.files[file] == nil {
                chosen.insert(file)
                added[file] = "not in the map (new since the map was made, or without mutants then): no record of which tests reach it"
            }
            for file in changedSinceMap where allFiles.contains(file) {
                chosen.insert(file)
                added[file] = added[file] ?? "changed since the map was made: its entry may be out of date"
            }
        }
        for file in changedProduction where allFiles.contains(file) {
            chosen.insert(file)
            added[file] = "changed in this range (run --since covers its changed lines too)"
        }

        let basis: Basis = fallback.isEmpty && map != nil ? .map : .fallback
        let files: [String]
        if basis == .fallback {
            files = allFiles.sorted()
            added = [:]
        } else {
            files = chosen.filter(allFiles.contains).sorted()
            let outside = allFiles.count - files.count
            if outside > 0 {
                omissions.append("\(outside) of \(allFiles.count) production files are left out because the map says that no selected suite evaluated a mutant in them. A selected test can still depend on them through values that other code stored, which the map does not record")
            }
        }

        var notGiven: [String]?
        var notChanged: [String]?
        if !explicitTests.isEmpty {
            let givenSet = Set(explicitTests)
            notGiven = found.filter { id in !givenSet.contains { covers($0, id) } }
            notChanged = explicitTests.filter { id in !found.contains { covers($0, id) || covers(id, $0) } }.sorted()
        }
        return Plan(testFiles: changedTests.sorted { $0.path < $1.path }, tests: tests, files: files, basis: basis,
                    fallbackReasons: Array(Set(fallback)).sorted(), addedFiles: added, omissions: omissions,
                    notGiven: notGiven, notChanged: notChanged)
    }

    /// Whether the test identifier `outer` selects `inner` (`Target` selects `Target/Suite`, which selects
    /// `Target/Suite/test()`). A trailing `()` is ignored on both sides.
    public static func covers(_ outer: String, _ inner: String) -> Bool {
        func trimmed(_ id: String) -> String { id.hasSuffix("()") ? String(id.dropLast(2)) : id }
        let a = trimmed(outer), b = trimmed(inner)
        return a == b || b.hasPrefix(a + "/")
    }
}
