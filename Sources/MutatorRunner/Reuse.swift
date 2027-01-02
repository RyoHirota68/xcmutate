#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import MutatorCore

/// Results of earlier runs that a later run may take over instead of running the mutant again (`--reuse`).
///
/// Only **Killed** is reused, and only while nothing that the verdict rests on can have changed:
///
/// | Condition | How it is checked |
/// |---|---|
/// | The same tool and the same way of building and testing | Tool version, toolchain version (`xcodebuild -version`; with `--runner swiftpm` also `swift --version`), and `BuildTestIdentity` (runner, project or package, scheme, destination, test plan, filters, build and test arguments, build settings, prepare command and test selection) are hashed into `environment`. When the toolchain version cannot be read, nothing is reused or kept |
/// | No product code changed, anywhere | `productState` hashes every file of the repository that is not on the test side. One changed byte in any of them and nothing is reused |
/// | No shared test code changed | `supportState` hashes the test-side files that declare no tests (helpers, mocks, resources), and the files that declare tests and also something other files can use (`TestDeclarations.sharedDeclarations`: a helper function, a type, an extension, a static member of a suite), whole |
/// | The mutant is the same | Same stable key, and the same tokens in the declaration that encloses it |
/// | A test that killed it is unchanged and still runs | Every file that declares or extends the test's type or one of its superclasses is byte-identical, and the baseline of this run ran a test with that identifier |
/// | The Killed was confirmed as this run asks | Each entry records the `--confirm-kills` mode of the run that killed the mutant and whether the detection rests on the tests that reach the mutant alone (`narrowedOnly`); `ReuseStore.Entry.satisfies` compares that with the mode of this run |
///
/// Survived, NotReached, Crash, Timeout and everything else are run again: a new test can reach or kill a mutant
/// that no earlier test did, and that cannot be known without running.
///
/// What is assumed and not checked: that what a file with tests offers other files is seen by its syntax (a test
/// that reaches into another file in a way `TestDeclarations.sharedDeclarations` does not list, such as an
/// instance of another suite, is not seen); that tests do not depend on each other's order or leftovers; and
/// that nothing outside the repository changed (the toolchain is covered by the Xcode version, the operating system
/// and the simulator runtime are not). A full run without `--reuse` is the way to be sure, and should be made
/// regularly.
public struct ReuseStore: Codable, Sendable, Equatable {
    public static let formatVersion = 1

    public struct Killer: Codable, Sendable, Equatable {
        public var test: String
        /// Files that declare the test's type and its superclasses (relative to the copied root) → SHA-256.
        public var files: [String: String]
    }

    public struct Entry: Codable, Sendable, Equatable {
        /// SHA-256 of the tokens of the enclosing declaration.
        public var declaration: String
        public var killers: [Killer]
        public var recordedAt: String
        public var commit: String?
        /// The `--confirm-kills` mode of the run that killed the mutant. Absent in entries written before it was
        /// recorded: such an entry is not reused, since what confirmed its Killed is not known.
        public var confirmation: KillConfirmation?
        /// True when the detection rests on the tests that reach the mutant alone (`--select-tests reach`, a
        /// detection that the whole selection was not asked about). Kept on the reused result.
        public var narrowedOnly: Bool?
        /// The suites that the detecting run was narrowed to (`selectedTests` of the result). Kept on the reused result.
        public var selectedTests: [String]?

        /// Whether the evidence of this entry is at least what a run with `requested` would have for a Killed.
        ///
        /// - `full` asks for a detection by the whole selection: an entry of `full`, or of `auto` or `all` whose
        ///   detection did not rest on narrowed tests (those modes are `auto` and more, and a detection by the whole
        ///   selection is what `full` would have run).
        /// - `auto` is satisfied by `auto`, `all` and `full`, which do what it does and more.
        /// - `none` (a failing run counts as it is) is satisfied by every mode.
        /// - `all` and `restore` only by themselves: `all` repeats every failing run, which no other mode does, and
        ///   `restore` stands for a run without mutants differently from the others.
        public func satisfies(_ requested: KillConfirmation) -> Bool {
            guard let confirmation else { return false }
            if confirmation == requested { return requested != .full || narrowedOnly != true }
            switch requested {
            case .none: return true
            case .auto: return confirmation == .all || confirmation == .full
            case .full: return (confirmation == .auto || confirmation == .all) && narrowedOnly != true
            case .all, .restore: return false
            }
        }
    }

    public var version = formatVersion
    public var toolVersion: String
    public var environment: String
    public var productState: String
    public var supportState: String
    /// The rule that `supportState` was computed by (`ReuseState.supportRule`). Absent in stores written before
    /// files with tests and shared declarations were hashed: their support state never equals a new one.
    public var supportRule: Int?
    /// Stable key → entry.
    public var entries: [String: Entry] = [:]

    static func load(_ url: URL) -> ReuseStore? {
        guard let data = try? Data(contentsOf: url), let store = try? JSONDecoder().decode(ReuseStore.self, from: data),
              store.version == formatVersion else { return nil }
        return store
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// The state of the working tree that reuse depends on.
public struct ReuseState: Sendable, Equatable {
    /// The version of what `supportState` covers, hashed into it. 2: also the files that declare tests and shared
    /// declarations (#658). A store written under another rule has another support state, so none of its entries is
    /// taken over or carried into the next store.
    public static let supportRule = 2

    public var productState: String
    public var supportState: String
    /// Why the files of the tree could not be listed (nil: they were). Then the states match no store: nothing is
    /// reused, and the store of this run matches no later one.
    public var unlisted: String? = nil
    /// Test-side Swift files that declare tests or types → SHA-256.
    public var testFiles: [String: String]
    /// Type name → test-side files that declare or extend a type of that name.
    public var declaringFiles: [String: Set<String>]
    /// Type name → names in the inheritance clauses of its declarations.
    public var inherited: [String: Set<String>]
    /// `@Test` functions at file level → files.
    public var topLevelTests: [String: Set<String>]

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A file of the test side: in a directory named like a test target, named like a test file, or importing a
    /// test framework.
    static func isTestSide(_ path: String, source: () -> String?) -> Bool {
        if TestSelector.isTestPath(path) || FileSelector.conventionalTestDirectory(of: path) != nil { return true }
        guard path.hasSuffix(".swift"), let text = source() else { return false }
        return FileSelector.importsTestFramework(text)
    }

    /// Reads every file under `root` (as the work copy would copy it) once.
    /// - Parameters:
    ///   - ignoring: absolute paths of files this tool writes that are left out (the reports and the history), matched
    ///     as `RunSession.pathsInside` resolves them.
    ///   - ignoringUntracked: absolute paths of files this tool writes that are left out only when they are known to be
    ///     untracked (`--progress-file`, `--write-impact-map`; `RunSession.untrackedFiles`): one at the path of a
    ///     tracked file (a source or a test) does not hide a change of that file.
    ///   - excluding: directories left out, as the work copy leaves them out (the work directory).
    public static func scan(root: URL, ignoring: Set<String> = [], ignoringUntracked: Set<String> = [], excluding: [URL] = [], interruptedBy stop: RunStop?) -> ReuseState {
        let files: [String]
        do {
            files = try WorkCopy.listFiles(root: root, excluding: excluding, interruptedBy: stop).sorted()
        } catch {
            // An empty list would give the same states every time the listing fails, whatever the files hold
            let unique = "unlisted " + UUID().uuidString
            return ReuseState(productState: unique, supportState: unique, unlisted: "\(error)", testFiles: [:], declaringFiles: [:], inherited: [:], topLevelTests: [:])
        }
        let excluded = RunSession.untrackedFiles(among: ignoringUntracked, root: root, interruptedBy: stop)
            .union(RunSession.pathsInside(top: root, Array(ignoring)))
        return scan(paths: files.filter { !excluded.contains($0) }) {
            try? Data(contentsOf: root.appendingPathComponent($0))
        }
    }

    static func scan(paths: [String], read: (String) -> Data?) -> ReuseState {
        var product = SHA256()
        var support = SHA256()
        support.update(data: Data("support-rule=\(supportRule)".utf8))
        support.update(data: Data([0]))
        var state = ReuseState(productState: "", supportState: "", testFiles: [:], declaringFiles: [:], inherited: [:], topLevelTests: [:])
        for path in paths.sorted() {
            guard let data = read(path) else { continue }
            let hash = sha256(data)
            let text = path.hasSuffix(".swift") ? String(decoding: data, as: UTF8.self) : nil
            func add(_ hasher: inout SHA256) {
                hasher.update(data: Data(path.utf8))
                hasher.update(data: Data([0]))
                hasher.update(data: Data(hash.utf8))
            }
            guard isTestSide(path, source: { text }) else {
                add(&product)
                continue
            }
            guard let text else {
                add(&support)
                continue
            }
            let declarations = TestDeclarations.scan(source: text)
            guard declarations.declaresTests else {
                add(&support)
                continue
            }
            // A helper, a type or an extension that other files can use, written next to tests: a change of the file can
            // change what tests elsewhere do, so the whole file counts as shared test code. Its tests are indexed as well
            if !declarations.sharedDeclarations.isEmpty { add(&support) }
            state.testFiles[path] = hash
            for (type, parents) in declarations.types {
                state.declaringFiles[type, default: []].insert(path)
                state.inherited[type, default: []].formUnion(parents)
            }
            for name in declarations.topLevelTests { state.topLevelTests[name, default: []].insert(path) }
        }
        state.productState = product.finalize().map { String(format: "%02x", $0) }.joined()
        state.supportState = support.finalize().map { String(format: "%02x", $0) }.joined()
        return state
    }

    /// The files that a test with this identifier is declared in (`Suite/test()`, `Outer/Inner/test(x:)`, or a
    /// `@Test` function at file level), with the files of the superclasses of its types; nil if the identifier
    /// cannot be traced to files, and then nothing is reused on its account.
    public func files(ofTest identifier: String) -> [String: String]? {
        var components = identifier.split(separator: "/").map(String.init)
        guard let function = components.popLast() else { return nil }
        var paths: Set<String> = []
        if components.isEmpty {
            let name = String(function.prefix { $0 != "(" })
            guard let declared = topLevelTests[name], !declared.isEmpty else { return nil }
            paths = declared
        }
        var pending = components
        var seen: Set<String> = []
        while let type = pending.popLast() {
            guard seen.insert(type).inserted else { continue }
            guard let declared = declaringFiles[type], !declared.isEmpty else {
                // A type of the identifier itself must be found; a superclass outside the test side (XCTestCase) need not
                if components.contains(type) { return nil }
                continue
            }
            paths.formUnion(declared)
            pending += Array(inherited[type] ?? [])
        }
        guard !paths.isEmpty else { return nil }
        var result: [String: String] = [:]
        for path in paths {
            guard let hash = testFiles[path] else { return nil }
            result[path] = hash
        }
        return result
    }
}

public enum Reuse {
    /// Hash of everything about the tool and the way of building and testing that a verdict depends on: the version
    /// of the tool and of the toolchain (`BuildTestIdentity.toolchain`), and `BuildTestIdentity` (the runner, the
    /// project or package, scheme, destination, test plan, filters, build and test arguments in their order, build
    /// settings, prepare command and the way the tests are chosen).
    static func environment(config: RunConfiguration, toolchain: String) -> String {
        let parts = ["tool=\(ToolInfo.version)", "toolchain=\(toolchain)", "identity=" + BuildTestIdentity(config: config).text]
        return ReuseState.sha256(Data(parts.joined(separator: "\u{0}").utf8))
    }

    static func declarationHash(source: String, mutant: Mutant) -> String {
        ReuseState.sha256(Data(TestDeclarations.tokenText(source: source, lines: mutant.scope.lines).utf8))
    }

    public struct Decision: Equatable, Sendable {
        /// Stable key → the tests that killed the mutant and are unchanged.
        public var reusable: [String: [String]] = [:]
        /// Why nothing at all is reused (nil when the store as a whole is usable).
        public var refusal: String?
        /// Stable keys whose entry would otherwise be reused but whose Killed was not confirmed as this run asks
        /// (`ReuseStore.Entry.satisfies`): these mutants are run.
        public var unconfirmed: Set<String> = []
    }

    /// Which of `mutants` take over the Killed of the store.
    /// - Parameter declarations: stable key → hash of the enclosing declaration now.
    /// - Parameter baselineTests: identifiers of the tests that the baseline of this run ran; nil if not known.
    /// - Parameter confirmation: the `--confirm-kills` mode of this run.
    public static func decide(store: ReuseStore?, environment: String, state: ReuseState, declarations: [String: String],
                              baselineTests: Set<String>?, confirmation: KillConfirmation) -> Decision {
        if let unlisted = state.unlisted { return Decision(refusal: "the files of the tree could not be read to compare them with the earlier run: \(unlisted)") }
        guard let store else { return Decision(refusal: "there are no results of an earlier run with --reuse in this work directory") }
        guard store.toolVersion == ToolInfo.version, store.environment == environment else {
            return Decision(refusal: "the tool, the toolchain, the runner or the options for building and testing differ from the earlier run")
        }
        guard store.productState == state.productState else {
            return Decision(refusal: "files outside the tests changed since the earlier run (any such change can alter any result)")
        }
        guard store.supportState == state.supportState else {
            guard store.supportRule != nil else {
                return Decision(refusal: "the earlier run was made by a version that did not count helpers declared in files with tests as shared test code")
            }
            return Decision(refusal: "shared test code changed since the earlier run: test-side files that declare no tests (helpers, resources), or files with tests that also declare something other files can use (a helper function, a type, an extension, a static member of a suite)")
        }
        guard let baselineTests else {
            return Decision(refusal: "the tests that the baseline ran could not be listed")
        }
        var decision = Decision()
        for (key, hash) in declarations {
            guard let entry = store.entries[key], entry.declaration == hash else { continue }
            let valid = entry.killers.filter { killer in
                !killer.files.isEmpty && baselineTests.contains(killer.test) && state.files(ofTest: killer.test) == killer.files
            }
            guard !valid.isEmpty else { continue }
            guard entry.satisfies(confirmation) else {
                decision.unconfirmed.insert(key)
                continue
            }
            decision.reusable[key] = valid.map(\.test).sorted()
        }
        return decision
    }

    /// The results that `mutants` take over from the store: Killed, by the tests of the decision, with no stronger
    /// evidence than the run that stored them had (`narrowedOnly` and `selectedTests` as they were).
    public static func replay(_ decision: Decision, store: ReuseStore?, mutants: [Mutant]) -> [MutantResult] {
        mutants.compactMap { mutant in
            guard let tests = decision.reusable[mutant.key], let entry = store?.entries[mutant.key] else { return nil }
            var result = MutantResult(mutant: mutant, status: .killed, killedBy: tests, durationSeconds: nil, attempts: 0,
                                      detail: "not run: killed by \(tests.first ?? "a test") in the run of \(entry.recordedAt)\(entry.commit.map { " (commit \($0.prefix(12)))" } ?? ""); the product code and that test are unchanged (--reuse)")
            result.reused = true
            result.narrowedOnly = entry.narrowedOnly
            result.selectedTests = entry.selectedTests
            return result
        }
    }

    /// The store after a run: the earlier entries while they describe the same state, without the mutants that were
    /// run again, plus the mutants that this run killed.
    /// - Parameter confirmation: the `--confirm-kills` mode of this run, recorded with each new entry.
    public static func updated(_ earlier: ReuseStore?, environment: String, state: ReuseState, results: [MutantResult],
                               declarations: [String: String], commit: String?, confirmation: KillConfirmation,
                               now: Date = Date()) -> ReuseStore {
        var store = ReuseStore(toolVersion: ToolInfo.version, environment: environment, productState: state.productState, supportState: state.supportState,
                               supportRule: ReuseState.supportRule)
        if let earlier, earlier.toolVersion == store.toolVersion, earlier.environment == environment,
           earlier.productState == state.productState, earlier.supportState == state.supportState {
            store.entries = earlier.entries
        }
        let date = ISO8601DateFormatter().string(from: now)
        for result in results where result.reused != true {
            let key = result.mutant.key
            store.entries[key] = nil
            // Not a Killed whose tests are not all named (#633): a result taken over would not say so
            guard result.status == .killed, result.killedByIncomplete != true, let declaration = declarations[key] else { continue }
            let killers = result.killedBy.compactMap { test -> ReuseStore.Killer? in
                state.files(ofTest: test).map { ReuseStore.Killer(test: test, files: $0) }
            }
            guard !killers.isEmpty else { continue }
            store.entries[key] = ReuseStore.Entry(declaration: declaration, killers: killers, recordedAt: date, commit: commit,
                                                  confirmation: confirmation, narrowedOnly: result.narrowedOnly == true ? true : nil,
                                                  selectedTests: result.selectedTests)
        }
        return store
    }
}

/// The identifiers of the tests in a result bundle (`Suite/test()`), as `killedBy` names them.
enum TestCaseList {
    static func load(_ bundle: URL, interruptedBy stop: RunStop?) -> Set<String>? {
        guard let result = try? Subprocess.capture(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", bundle.path, "--compact"], timeout: 300, interruptedBy: stop),
              result.status == 0, let start = result.output.firstIndex(of: "{"),
              let json = try? JSONSerialization.jsonObject(with: Data(result.output[start...].utf8)) as? [String: Any] else { return nil }
        return parse(json)
    }

    static func parse(_ json: [String: Any]) -> Set<String> {
        var identifiers: Set<String> = []
        func walk(_ node: [String: Any]) {
            if node["nodeType"] as? String == "Test Case", let identifier = node["nodeIdentifier"] as? String { identifiers.insert(identifier) }
            for child in node["children"] as? [[String: Any]] ?? [] { walk(child) }
        }
        for node in json["testNodes"] as? [[String: Any]] ?? [] { walk(node) }
        return identifiers
    }
}
