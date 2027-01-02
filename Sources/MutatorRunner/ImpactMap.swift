import Foundation
import MutatorCore

/// `--write-impact-map` and `--select-tests impact`: which suites ran the code of which file, recorded by one run
/// (a nightly run of whole files) and used by a later run to choose its tests.
///
/// Only the choice of tests is taken from the map. Every verdict of the later run comes from its own runs, with its
/// own baseline, so the map can make a run look at fewer tests, never give it a wrong Killed. What it can do is leave
/// out a test that would have reached or detected a mutant: such a run reports among the selected tests, as
/// `--only-testing` does, and a full run stays the reference.
public struct ImpactMap: Codable, Sendable, Equatable {
    public static let formatVersion = 1
    /// A file whose code ran outside any test (at app launch), or that a suite reached that cannot be named for
    /// certain: every test may depend on it.
    public static let everything = "*"

    public var version = formatVersion
    public var tool: String
    /// The commit the map was made at, and whether the working tree had changes then.
    public var commit: String
    public var dirty: Bool
    /// Every suite of that run's selection (`-only-testing:` identifiers).
    public var suites: [String]
    /// Mutated file (relative to the root) → the suites whose tests evaluated a switch in it, or [`everything`].
    public var files: [String: [String]]
    /// Whether the run had every mutant of each of its files: false for a run with --since, --only, --max-mutants or
    /// --shard, whose map records a suite's reach only through the lines that had mutants. Nil in a map of an earlier
    /// version, which did not say.
    public var wholeFiles: Bool?
    /// Whether every test of each suite in `suites` ran: false with --only-testing of single tests, --skip-testing, a
    /// test plan (which may skip tests) or tests skipped at run time (XCTSkip, `.disabled`), whose map records a suite's reach only through the tests that ran.
    public var wholeSuites: Bool?
    /// The settings that decide which mutants exist (operators, arid calls, excluded declarations, switches per
    /// expression, the platform), as the report's `generator` has them: a run with other settings has other mutants, which the
    /// map's suites may reach in files that the map does not list for them.
    public var generator: [String]?
    /// The tests that the run's baseline ran, and of those the skipped ones: a later run of the same commit that runs
    /// other tests (another test plan, other filters, tests skipped on one machine and not another) is not described
    /// by the map.
    public var testCount: Int?
    public var skippedTests: Int?

    /// The map of a baseline with per-test reach.
    static func make(reach: TestReach, suites: [TestSuiteInfo], mutants: [Mutant], commit: String, dirty: Bool, wholeFiles: Bool,
                     wholeSuites: Bool, generator: [String], testCount: Int, skippedTests: Int) -> ImpactMap {
        var files: [String: Set<String>] = [:]
        for mutant in mutants {
            if files[mutant.file] == nil { files[mutant.file] = [] }
            guard reach.reached.contains(mutant.id) else { continue }
            if reach.outside.contains(mutant.id) {
                files[mutant.file]?.insert(everything)
                continue
            }
            for name in reach.suites[mutant.id] ?? [] {
                let matches = suites.filter { $0.name == name || $0.identifier == name }
                if matches.count == 1, let suite = matches.first, !suite.identifier.isEmpty {
                    files[mutant.file]?.insert(suite.onlyTestingIdentifier)
                } else {
                    files[mutant.file]?.insert(everything)
                }
            }
        }
        return ImpactMap(tool: ToolInfo.version, commit: commit, dirty: dirty,
                         suites: Array(Set(suites.filter { !$0.identifier.isEmpty }.map(\.onlyTestingIdentifier))).sorted(),
                         files: files.mapValues { $0.contains(everything) ? [everything] : $0.sorted() }, wholeFiles: wholeFiles,
                         wholeSuites: wholeSuites, generator: generator, testCount: testCount, skippedTests: skippedTests)
    }

    /// The tests a later run selects for files changed since the map's commit, or why it runs all of them.
    ///
    /// A changed test file adds the suites of the map that it declares or extends, and its test types: the types that
    /// hold tests, the classes that inherit tests, and the subclasses of these in any test file (they run the tests
    /// they inherit under their own names). A test type is taken from the map when the map has a suite of its name and
    /// the type was there when the map was made: one test file declares a type of that name, and declared it holding
    /// tests at the map's commit.
    /// Any other test type is new, and is selected as `Target/Type` only when the selection has one test target and
    /// the type is declared at file level under its Swift name. A class of a changed test file whose tests cannot be
    /// told (its superclass is not known to hold tests or to hold none) counts as a test type whose identifier cannot
    /// be told. Without a certain identifier the whole selection runs, even when other files chose suites: an
    /// identifier that names no suite would leave the new tests out without a word.
    /// - Parameters:
    ///   - changed: files changed since the map's commit (committed, uncommitted and untracked), relative to the root.
    ///   - source: the current contents of a file, nil if it no longer exists.
    ///   - testTargets: the test targets of the current selection, UI test targets included (to name a suite that the
    ///     map does not know yet).
    ///   - testFiles: every test file of the tree (tracked and untracked), to follow superclasses and find subclasses.
    ///   - sourceAtMapCommit: the contents of a file at the map's commit, nil if it did not exist or cannot be read.
    ///   - declaredOnceInTree: whether the tree (Swift and Objective-C files) declares exactly one type of this name;
    ///     false when that cannot be read.
    ///   - subclassesOutsideTestFiles: the files other than the Swift test files (Swift files outside the test paths,
    ///     Objective-C files anywhere) that declare a class inheriting from one of these names, or a type alias for one;
    ///     nil when that cannot be read.
    ///   - rootPrefix: the path of the root from the top level of the repository, ending in `/` (empty at the top
    ///     level). `changed` is relative to the root; documentation and `.github/` are told by their path from the top
    ///     level, so that the root's own `docs/` (which may hold resources of the tests) counts as any other file.
    public func selection(changed: [String], source: (String) -> String?, testTargets: [String], testFiles: [String] = [],
                          sourceAtMapCommit: (String) -> String? = { _ in nil },
                          declaredOnceInTree: (String) -> Bool = { _ in false },
                          subclassesOutsideTestFiles: ([String]) -> [String]? = { _ in [] }, rootPrefix: String = "") -> Selection {
        var chosen: Set<String> = []
        var reasons: [String] = []
        var newSuites: Set<String> = []
        let files = changed.sorted()
        let changedFiles = Set(files)
        func isSwiftTest(_ file: String) -> Bool { !Self.outsideTheBuild(rootPrefix + file) && file.hasSuffix(".swift") && TestSelector.isTestPath(file) }
        // Every test file, read once
        var scanned: [String: TestDeclarations] = [:]
        for file in Set(testFiles).union(files) where isSwiftTest(file) {
            if let text = source(file) { scanned[file] = Self.plainNames(TestDeclarations.scan(source: text)) }
        }
        var scannedAtMapCommit: [String: TestDeclarations?] = [:]
        func atMapCommit(_ file: String) -> TestDeclarations? {
            if let known = scannedAtMapCommit[file] { return known }
            let result = sourceAtMapCommit(file).map { Self.plainNames(TestDeclarations.scan(source: $0)) }
            scannedAtMapCommit[file] = result
            return result
        }
        let classes = scanned.keys.sorted().flatMap { file in (scanned[file]?.classes ?? []).map { (file: file, type: $0) } }
        let classesByName = Dictionary(grouping: classes.map(\.type), by: \.name)
        let nestedAnywhere = scanned.values.reduce(into: Set<String>()) { $0.formUnion($1.nestedTypes) }
        let renamedAnywhere = Set(classes.filter(\.type.objcRenamed).map(\.type.name))
        let privateAnywhere = Set(classes.filter(\.type.isPrivate).map(\.type.name))
        let swiftTestingAnywhere = scanned.values.reduce(into: Set<String>()) { $0.formUnion($1.swiftTestingTypes) }
        /// The test files that declare a type of this name (at any level).
        func declaring(_ type: String) -> [String] { scanned.filter { $0.value.declaredTypes.contains(type) }.map(\.key).sorted() }
        let mapNames = Set(suites.compactMap { $0.split(separator: "/").last.map(String.init) })
        let mapTargets = Set(suites.compactMap { $0.split(separator: "/").first.map(String.init) })
        // Type aliases of the test files: a class that inherits through one inherits from the type it stands for. A name
        // that two files alias differently, or that is also the name of a class, is ambiguous ("")
        let aliases = scanned.values.reduce(into: [String: String]()) { result, declarations in
            for (alias, target) in declarations.typeAliases {
                result[alias] = classesByName[alias] == nil && (result[alias] == nil || result[alias] == target) ? target : ""
            }
        }
        func resolved(_ name: String) -> String {
            var name = name
            var seen: Set<String> = []
            while let target = aliases[name], seen.insert(name).inserted { name = target }
            return aliases[name] != nil ? "" : name   // the loop stopped in a cycle: ambiguous too
        }
        /// The superclass of a class as the graph follows it: through type aliases; "" when ambiguous.
        func superclass(of type: DeclaredClass) -> String? { type.firstInherited.map(resolved) }
        /// A first inherited name that shows by itself that the class holds no tests: one of the fixed lists (not
        /// XCTestCase, whose subclasses are suites).
        func frameworkWithoutTests(_ type: DeclaredClass) -> Bool {
            guard let first = type.firstInherited, first != "XCTestCase" else { return false }
            return Self.protocolsWithoutTests.contains(first) || Self.classesWithoutTests.contains(first)
        }
        /// Whether a superclass leads to tests: it is XCTestCase, a suite of the map or a spec base, or a class of the
        /// test files that inherits from one. Nil otherwise: a name that the test files declare may stand for a type of
        /// another target or of an imported module, so a class of the test files never shows that a chain holds none.
        func reachesTests(_ name: String, visiting: Set<String>) -> Bool? {
            if name == "XCTestCase" || mapNames.contains(name) || Self.specBases.contains(name) { return true }
            for type in classesByName[name] ?? [] {
                if let next = superclass(of: type), !visiting.contains(next), reachesTests(next, visiting: visiting.union([name])) == true { return true }
            }
            return nil
        }
        /// Whether XCTest runs the methods named test… of a type of this file: only the file's own declaration can say no
        /// (a class without a superclass or with one of the fixed lists, a protocol, a struct or an enum; one module
        /// cannot declare a second type of that name).
        func runByXCTest(_ type: String, in declarations: TestDeclarations) -> Bool? {
            // A type of that name nested somewhere in the file is another type than the one an extension at file level
            // extends: then the file's declarations do not say no
            let nested = declarations.nestedTypes.contains(type)
            let own = declarations.classes.filter { $0.name == type }
            if own.isEmpty {
                if !nested, declarations.protocols.contains(type) || declarations.declaredTypes.contains(type) { return false }
                return reachesTests(type, visiting: []) == true ? true : nil
            }
            let found = own.map { type -> Bool? in
                guard let first = superclass(of: type) else { return false }
                if frameworkWithoutTests(type) { return false }
                return type.firstInheritedQualified ? nil : reachesTests(first, visiting: [type.name])
            }
            return found.contains(true) ? true : found.contains(nil) || nested ? nil : false
        }
        // The types that hold tests: the map's suites, Quick's specs, and the test types of the test files that a suite
        // runs or may run
        let holdTests = mapNames.union(Self.specBases).union(scanned.values.reduce(into: Set<String>()) { result, declarations in
            result.formUnion(declarations.swiftTestingTypes.filter { !Self.classesWithoutTests.contains($0) && !Self.protocolsWithoutTests.contains($0) })
            // (not a class or protocol of the fixed lists: an `extension XCTestCase` with a helper `testableURL(_:)` makes no
            // suite of XCTestCase, nor of its subclasses)
            result.formUnion(declarations.testTypes.filter { !Self.classesWithoutTests.contains($0) && !Self.protocolsWithoutTests.contains($0)
                && runByXCTest($0, in: declarations) != false })
        })
        /// Whether a superclass holds or inherits tests, as far as the test files show.
        func inheritsTests(_ name: String, visiting: Set<String>) -> Bool {
            if holdTests.contains(name) { return true }
            return (classesByName[name] ?? []).contains { type in
                guard let next = superclass(of: type), !next.isEmpty, !visiting.contains(next) else { return false }
                return inheritsTests(next, visiting: visiting.union([name]))
            }
        }
        /// Whether the tests of a class of a changed file cannot be told: it neither holds tests as far as the test files
        /// show, nor inherits them, nor has a declaration that shows it holds none.
        func testsUnknown(_ type: DeclaredClass) -> Bool {
            if holdTests.contains(type.name) { return false }
            guard let first = superclass(of: type), !frameworkWithoutTests(type) else { return false }
            // Not known: a superclass written with its module, and one that does not lead to tests as far as the test
            // files show. That includes XCTestCase itself (a direct subclass without methods named test… may make its tests
            // at run time: defaultTestSuite, testInvocations) and an ambiguous alias ("")
            return type.firstInheritedQualified || !inheritsTests(first, visiting: [type.name])
        }
        /// The classes of any test file that inherit from `type`, directly or not (also through an ambiguous alias,
        /// which may stand for it), with their files.
        func subclasses(of type: String) -> [(file: String, type: String)] {
            var names: Set<String> = [type]
            var found: [(file: String, type: String)] = []
            var grew = true
            while grew {
                grew = false
                for entry in classes where !names.contains(entry.type.name) {
                    if let first = superclass(of: entry.type), first.isEmpty || names.contains(first) {
                        names.insert(entry.type.name)
                        found.append((entry.file, entry.type.name))
                        grew = true
                    }
                }
            }
            return found
        }
        /// The names through which a class may name `type` as its superclass: itself, and the aliases of the test files
        /// that stand or may stand for it.
        func namesOf(_ type: String) -> [String] { [type] + aliases.keys.filter { resolved($0) == type || resolved($0).isEmpty }.sorted() }
        func known(_ type: String) -> [String] { suites.filter { $0.hasSuffix("/" + type) } }
        for file in files {
            if Self.outsideTheBuild(rootPrefix + file) { continue }
            guard file.hasSuffix(".swift") else {
                reasons.append("\(file) is not a Swift file: resources, storyboards and project settings can change what any test sees")
                continue
            }
            if TestSelector.isTestPath(file) {
                guard let declarations = scanned[file] else { continue }   // a test file that was removed: its tests are gone
                guard declarations.declaresTests, declarations.topLevelTests.isEmpty else {
                    reasons.append(declarations.declaresTests
                                   ? "\(file) declares tests outside a type, which cannot be selected by suite"
                                   : "\(file) is a test helper that declares no tests: any suite may use it")
                    continue
                }
                // The suites of the map that the file declares or extends
                for type in declarations.types.keys { chosen.formUnion(known(type)) }
                // The test types of the file, the classes whose tests cannot be told, and the subclasses that run
                // their tests under their own names. A struct or enum that does not hold tests, or a class without an
                // inheritance clause, holds none.
                var unknown: Set<String> = []
                // Swift Testing types that the file extends without declaring them: a suite's identifier names the
                // module that declares the type, which may be another one than the test target
                var swiftTestingOnlyExtended: Set<String> = []
                // Types of the fixed lists (XCTestCase, NSObject, …) that the file extends with methods named test…
                var frameworkExtended: Set<String> = []
                var candidates: [(file: String, type: String)] = []
                // Methods named test… whose suite cannot be told (XCTest may or may not run them: a helper with a method
                // `testValue(_:)` is no suite), and Swift Testing tests added to a type that the file only extends
                for type in declarations.testTypes.sorted() {
                    if Self.classesWithoutTests.contains(type) || Self.protocolsWithoutTests.contains(type) { frameworkExtended.insert(type); continue }
                    if declarations.swiftTestingTypes.contains(type) {
                        if !declarations.declaredTypes.contains(type) { swiftTestingOnlyExtended.insert(type) }
                        continue
                    }
                    // (a suite of the map is run by XCTest whatever its superclass, one that the test files do not show)
                    if runByXCTest(type, in: declarations) == nil, !mapNames.contains(type) { unknown.insert(type) }
                }
                // The types of the file that hold or inherit tests (with methods of their own, or a class that inherits a
                // suite, or a suite that the file extends with a helper): each runs what changed, and so do its subclasses
                // (unless the file's own declaration shows that XCTest does not run it and no Swift Testing test is added to
                // it: a struct or protocol that another file extends with methods named test…; a suite of the map is added
                // above whatever its declaration)
                for type in declarations.types.keys.sorted() where inheritsTests(type, visiting: [])
                    && (swiftTestingAnywhere.contains(type) || runByXCTest(type, in: declarations) != false) {
                    candidates.append((file, type))
                }
                // (a class that holds or inherits tests is a candidate above)
                for type in declarations.classes where testsUnknown(type) {
                    candidates.append((file, type.name))
                    unknown.insert(type.name)
                }
                // Methods named test… that no suite runs (a helper's `testValue(_:)`, a protocol's extension): the file is
                // a helper, which any suite may use
                // Every suite may inherit such methods (XCTest may run them in each subclass) or use them
                if !frameworkExtended.isEmpty {
                    reasons.append("\(file) adds methods named test… to \(frameworkExtended.sorted().joined(separator: ", ")): every suite may inherit or use them")
                    continue
                }
                if candidates.isEmpty {
                    reasons.append("\(file) is a test helper that declares no tests that a suite runs: any suite may use it")
                    continue
                }
                // What the file declares for other files (a function, a variable, a type that holds no tests, an extension of
                // one, a type alias, a protocol, an `#if` block at file level, whose contents are not judged; a member of a
                // type that is not selected), now or at the map's commit (a removed overload or default can change what
                // other suites call): a suite that is not selected may use it. A type of the file (declared or extended)
                // counts as selected only when the test files show that it runs tests, without the map's names (which may be
                // of another target, or of a type that held tests then) and without tests that other files add (which may be
                // of another target): one test file, and nothing else in the tree, declares the name, and that declaration
                // or this file adds tests to it that run. Its members and extensions run with it (members that other suites
                // reach by its name: #698)
                // (a file with `#if` may declare the type or its tests in a branch that is not built: the scan reads every
                // branch)
                func conditional(_ path: String) -> Bool { source(path)?.contains("#if") != false }
                func declaration(of type: String) -> TestDeclarations? {
                    let declaring = scanned.filter { $0.value.declaredTypes.contains(type) }
                    guard declaring.count == 1, let (path, declared) = declaring.first, declaredOnceInTree(type), !conditional(path) else { return nil }
                    return declared
                }
                /// Whether a class is an XCTest case along test-file classes declared once: under XCTestCase or a Quick spec.
                func isTestCase(_ type: String, visiting: Set<String>) -> Bool {
                    // (not through a type alias, which a file may declare in a branch of `#if`)
                    guard let declared = declaration(of: type)?.classes.first(where: { $0.name == type }), !declared.firstInheritedQualified,
                          aliases[declared.firstInherited ?? ""] == nil, let first = superclass(of: declared), !visiting.contains(first) else { return false }
                    return first == "XCTestCase" || Self.specBases.contains(first) || isTestCase(first, visiting: visiting.union([type]))
                }
                /// Whether a type holds tests of its own declaration or of this file, or inherits them from such a class.
                func holdsTests(_ type: String) -> Bool {
                    guard let declared = declaration(of: type) else { return false }
                    let files = [declared, declarations]
                    if files.contains(where: { $0.swiftTestingTypes.contains(type) }) { return true }
                    guard isTestCase(type, visiting: []) else { return false }
                    // (with a generic class along its chain, only methods of declarations: see xctestDeclaredTypes)
                    let generic = genericInChain(type)
                    if files.contains(where: { (generic ? $0.xctestDeclaredTypes : $0.xctestTypes).contains(type) }) { return true }
                    // (isTestCase has shown that the chain ends; a Quick spec makes its tests from its own spec())
                    guard let first = declared.classes.first(where: { $0.name == type }).flatMap({ superclass(of: $0) }) else { return false }
                    return Self.specBases.contains(first) || holdsTests(first)
                }
                /// A generic class runs no tests under its own name
                func isGeneric(_ type: String) -> Bool { declaration(of: type)?.classes.contains { $0.name == type && $0.isGeneric } == true }
                /// Whether the class or a class along its chain is generic (called after isTestCase, which has shown that
                /// the chain ends).
                func genericInChain(_ type: String) -> Bool {
                    guard let declared = declaration(of: type)?.classes.first(where: { $0.name == type }) else { return false }
                    guard !declared.isGeneric else { return true }
                    return superclass(of: declared).map(genericInChain) ?? false
                }
                func runsTests(_ type: String) -> Bool {
                    holdsTests(type) && !isGeneric(type)
                }
                // A type that the file only extends: selected when the file adds methods named test… to it, a class that
                // runs them (the one declaration of the name may be of another target, as a type of a dependency may be
                // what the file extends)
                let selectedHere = conditional(file) ? [] : Set(declarations.types.keys.filter { type in
                    declarations.declaredTypes.contains(type) ? runsTests(type) : declarations.xctestTypes.contains(type) && isTestCase(type, visiting: []) && !genericInChain(type)
                })
                func offered(_ entries: [String]) -> [String] {
                    entries.filter { entry in
                        let words = entry.split(separator: " ", maxSplits: 1).map(String.init)
                        // (names as the selected ones are, without backticks around a plain name)
                        func isSelected(_ name: String) -> Bool { selectedHere.contains(Self.plainIdentifier(name) ?? name) }
                        if ["class", "struct", "enum", "actor", "extension"].contains(words[0]) { return !isSelected(words.last ?? "") }
                        // "Type.member" and "Type: …" are members of a type that holds tests in this file
                        guard let end = words[0].firstIndex(where: { $0 == "." || $0 == ":" }) else { return true }
                        return !isSelected(String(words[0][..<end]))
                    }
                }
                let now = offered(declarations.sharedDeclarations)
                let removed = offered(atMapCommit(file)?.sharedDeclarations ?? []).filter { !declarations.sharedDeclarations.contains($0) }
                let shared = now + removed.map { "\($0) (removed since the map's commit)" }
                for candidate in candidates { candidates += subclasses(of: candidate.type) }
                // Each candidate once, by type and then file ("\n" sorts before every character of a name)
                let unique = Dictionary(candidates.map { ("\($0.type)\n\($0.file)", $0) }, uniquingKeysWith: { first, _ in first })
                for key in unique.keys.sorted() {
                    guard let (path, type) = unique[key] else { continue }
                    let mapped = known(type)
                    // Nested, or known to XCTest by another name, wherever it is declared
                    let nested = nestedAnywhere.contains(type)
                    let renamed = renamedAnywhere.contains(type)
                    let hidden = privateAnywhere.contains(type)
                    // The map's suite of that name is this type when one test file declares a type of that name, and
                    // that file declared it, holding tests, at the map's commit (so the map's run had it)
                    // (and was not nested or renamed then, so that the map's identifier is still its identifier)
                    let declared = declaring(type)
                    let then = declared.count == 1 ? (changedFiles.contains(declared[0]) ? atMapCommit(declared[0]) : scanned[declared[0]]) : nil
                    // Held tests then: declared them, or inherited from a suite that the map has (which held tests then)
                    // A map of a tree with changes, or of a run that left tests out, does not show that its run had the type
                    // nor one whose run did not cover the targets of this one; and the map's suite of that name is this
                    // type only if the tree declares no other type of that name (outside the test files too)
                    // (and under the same identifier then: not nested, no Objective-C name)
                    let heldTests = dirty || wholeSuites != true || !Set(testTargets).isSubset(of: mapTargets) || !declaredOnceInTree(type) ? false : then.map { old in
                        guard !old.nestedTypes.contains(type), !old.classes.contains(where: { $0.name == type && $0.objcRenamed }) else { return false }
                        // Swift Testing, or a class directly under XCTestCase with methods named test…, or under a suite of the map
                        return old.swiftTestingTypes.contains(type) || old.classes.contains { declared in
                            guard declared.name == type, !declared.firstInheritedQualified, let first = declared.firstInherited else { return false }
                            return (first == "XCTestCase" && old.testTypes.contains(type)) || mapNames.contains(first)
                        }
                    } ?? false
                    let plain = Self.plainIdentifier(type)
                    // Subclasses outside the test files would run the type's tests under names that cannot be told
                    // (none for a struct or an enum of the test files, or a final class)
                    let classDeclared = classesByName[type] ?? []
                    let cannotBeInherited = classDeclared.isEmpty ? !declared.isEmpty : classDeclared.allSatisfy(\.isFinal)
                    let outsideSubclasses: [String]? = cannotBeInherited ? [] : subclassesOutsideTestFiles(namesOf(type))
                    if outsideSubclasses?.isEmpty != true {
                        reasons.append("\(path): classes outside the test files may inherit the tests of \(type)"
                                       + (outsideSubclasses.map { " (\($0.joined(separator: ", ")))" } ?? " (the files could not be searched)")
                                       + ", and their test targets cannot be told")
                    } else if aliases[type] != nil {
                        reasons.append("\(path) extends \(type), a type alias of the test files: the suite that runs its tests cannot be told")
                    } else if !mapped.isEmpty, heldTests, !nested, !renamed, !hidden, plain != nil {
                        chosen.formUnion(mapped)
                        if testTargets.count == 1, let plain { chosen.insert("\(testTargets[0])/\(plain)") }
                    } else if path == file, unknown.contains(type), declarations.testTypes.contains(type) {
                        reasons.append("\(path) adds methods named test… to \(type), which the map does not know and which is not declared in a test file: whether XCTest runs them cannot be told")
                    } else if path == file, unknown.contains(type) {
                        let first = declarations.classes.first { $0.name == type }?.firstInherited ?? ""
                        reasons.append("\(path) declares the class \(type), which the map does not know and whose tests cannot be told: "
                                       + (first == "XCTestCase" ? "a subclass of XCTestCase without methods named test… may make its tests at run time"
                                                                : "it inherits from \(first), which is not known to hold tests or to hold none"))
                    } else if nested {
                        reasons.append("\(path) declares the suite \(type), which the map does not know, inside another type or by a qualified name: its test identifier cannot be told")
                    } else if renamed {
                        reasons.append("\(path) declares the suite \(type), which the map does not know, with an Objective-C name: XCTest knows it by that name")
                    } else if hidden {
                        reasons.append("\(path) declares the suite \(type), which the map does not know, as private or fileprivate: the Objective-C runtime may know it by a mangled name")
                    } else if swiftTestingOnlyExtended.contains(type) {
                        reasons.append("\(path) adds Swift Testing tests to \(type), which the map does not know and which the file only extends: the module that declares it, part of the suite's identifier, cannot be told")
                    } else if let plain, testTargets.count == 1 {
                        let identifier = "\(testTargets[0])/\(plain)"
                        chosen.insert(identifier)
                        if !suites.contains(identifier) { newSuites.insert(plain) }
                    } else if plain == nil {
                        reasons.append("\(path) declares the suite \(type), whose name is a raw identifier: its test identifier cannot be told")
                    } else {
                        reasons.append("\(path) declares the suite \(type), which the map does not know"
                                       + (mapped.isEmpty ? "" : " as this suite (it has \(mapped.joined(separator: ", ")), which cannot be shown to be this one)")
                                       + ", and its test target cannot be told: "
                                       + (testTargets.isEmpty ? "the selection has no test target"
                                                              : "the selection has \(testTargets.count) test targets (\(testTargets.sorted().joined(separator: ", ")))"))
                    }
                }
                // (after what the suites say, which names the more specific cause)
                if !shared.isEmpty {
                    reasons.append("\(file) declares \(shared.joined(separator: ", ")) besides its suites, which other files can use: a suite that is not selected may use it")
                }
                continue
            }
            guard let suitesOfFile = self.files[file] else {
                reasons.append("\(file) is not in the map (a new file, or one without mutants when the map was made)")
                continue
            }
            if suitesOfFile.contains(Self.everything) {
                reasons.append("code of \(file) runs outside the tests (app launch), or a suite that reaches it cannot be named for certain")
                continue
            }
            chosen.formUnion(suitesOfFile)
        }
        if !reasons.isEmpty { return .all(reasons: reasons) }
        return .suites(chosen.sorted(), newSuites: newSuites.sorted())
    }

    /// The declarations with the names of types as test identifiers have them (backticks around a plain name left
    /// out), so that `` `Pricing` `` and `Pricing` are one type. A raw identifier keeps its backticks.
    static func plainNames(_ declarations: TestDeclarations) -> TestDeclarations {
        func plain(_ name: String) -> String { plainIdentifier(name) ?? name }
        var result = declarations
        result.types = Dictionary(declarations.types.map { (plain($0.key), Set($0.value.map(plain))) }, uniquingKeysWith: { $0.union($1) })
        result.testTypes = Set(declarations.testTypes.map(plain))
        result.swiftTestingTypes = Set(declarations.swiftTestingTypes.map(plain))
        result.xctestTypes = Set(declarations.xctestTypes.map(plain))
        result.xctestDeclaredTypes = Set(declarations.xctestDeclaredTypes.map(plain))
        result.declaredTypes = Set(declarations.declaredTypes.map(plain))
        result.nestedTypes = Set(declarations.nestedTypes.map(plain))
        result.protocols = Set(declarations.protocols.map(plain))
        result.typeAliases = Dictionary(declarations.typeAliases.map { (plain($0.key), plain($0.value)) }, uniquingKeysWith: { $0 == $1 ? $0 : "" })
        result.classes = declarations.classes.map { type in
            var plainType = type
            plainType.name = plain(type.name)
            plainType.firstInherited = type.firstInherited.map(plain)
            return plainType
        }
        return result
    }

    /// The name of a type as a test identifier has it: without the backticks of an escaped name (`` `Cart` `` is
    /// `Cart`); nil for a raw identifier (`` `Cart totals` ``), whose identifier cannot be told.
    static func plainIdentifier(_ name: String) -> String? {
        guard name.hasPrefix("`") else { return name }
        let inner = name.dropFirst().dropLast()
        guard name.hasSuffix("`"), let first = inner.first, first == "_" || first.isLetter,
              inner.allSatisfy({ $0 == "_" || $0.isLetter || $0.isNumber }) else { return nil }
        return String(inner)
    }


    /// Superclasses of Quick's specs, whose tests come from `spec()`, not from methods named `test…`.
    static let specBases: Set<String> = ["QuickSpec", "AsyncSpec"]
    /// Classes of XCTest, Foundation, UIKit and AppKit that test doubles subclass; none declares tests.
    static let classesWithoutTests: Set<String> = ["XCTestCase", "NSObject", "Operation", "Thread", "URLProtocol", "URLSession", "UserDefaults",
                                                   "NotificationCenter", "FileManager", "Bundle", "JSONDecoder", "JSONEncoder", "UIResponder",
                                                   "UIApplication", "UIWindow", "UIView", "UIControl", "UIButton", "UILabel", "UIScrollView",
                                                   "UITableView", "UICollectionView", "UITableViewCell", "UICollectionViewCell", "UIViewController",
                                                   "UINavigationController", "UITabBarController", "UITableViewController",
                                                   "UICollectionViewController", "NSView", "NSViewController", "NSWindow", "NSWindowController"]
    /// Protocols of the standard library and Foundation: a class whose inheritance clause starts with one has no
    /// superclass, so no tests to inherit.
    static let protocolsWithoutTests: Set<String> = ["AnyObject", "Equatable", "Hashable", "Comparable", "Codable", "Encodable", "Decodable",
                                                     "Sendable", "Identifiable", "CustomStringConvertible", "CustomDebugStringConvertible",
                                                     "Error", "LocalizedError", "CaseIterable", "ObservableObject"]

    public enum Selection: Equatable, Sendable {
        /// Run these suites (empty: nothing that the map covers changed).
        case suites([String], newSuites: [String])
        /// Run the whole selection, for these reasons.
        case all(reasons: [String])
    }

    /// Files that are not part of what is built: documentation and CI settings.
    static func outsideTheBuild(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasSuffix(".md") || lower.hasPrefix(".github/") || lower.hasPrefix("docs/") || lower == "license"
    }
}

extension JSONEncoder {
    /// Sorted keys and indentation: a file that people diff and keep as an artifact.
    static var sortedPretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

extension GeneratorOptions {
    /// `ScoreHistory.generatorDescription` of these options: what the report's and the impact map's `generator` hold.
    /// With the platform, which decides the branches of `#if` that get mutants.
    public var settingsDescription: [String] {
        ScoreHistory.generatorDescription(operators: operators.map(\.rawValue), aridCalls: aridCallPatterns,
                                          excludedDeclarations: excludedDeclarationPatterns, maxSwitches: maxSwitchesPerExpression)
            + [RunTimeEstimate.platformDescription(targetPlatform)]
    }
}
