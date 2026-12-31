import Foundation
import Testing

/// action/compare-tests.py (the action's input test-only-pull-requests: compare): which files besides tests a pull
/// request may change and still be compared, and the accepted mutants under which both runs are made (issue #319).
/// The functions of the script are called with python3 on small git repositories; no run of the tool.
@Suite struct CompareTestsCompanionTests {
    /// Runs `body`, Python with `module` bound to compare-tests.py, in `directory`; its standard output and status.
    static func python(_ body: String, in directory: URL) throws -> (status: Int32, output: String) {
        let code = """
            import importlib.util, json, os, sys
            spec = importlib.util.spec_from_file_location("compare_tests", sys.argv[1])
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            os.chdir(sys.argv[2])
            """ + "\n" + body
        let done = try #require(runProcess("/usr/bin/python3", ["-c", code,
            repositoryRoot.appendingPathComponent("action/compare-tests.py").path, directory.path]))
        return (done.status, done.output)
    }

    static func git(_ directory: URL, _ arguments: String...) throws {
        let done = try #require(runProcess("/usr/bin/git", ["-C", directory.path, "-c", "user.name=t",
                                                           "-c", "user.email=t@example.invalid"] + arguments))
        #expect(done.status == 0, "git \(arguments): \(done.output)")
    }

    static func write(_ text: String, _ path: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func accepted(_ entries: [(key: String, reason: String, at: String)], keyVersion: Int = 1) -> String {
        let list = entries.map { "{\"acceptedAt\": \"\($0.at)\", \"key\": \"\($0.key)\", \"reason\": \"\($0.reason)\"}" }
        return "{\"accepted\": [\(list.joined(separator: ", "))], \"keyVersion\": \(keyVersion), \"version\": 1}\n"
    }

    @Test func companionsAreTheRootDocumentsDocsChangelogEntriesAndTheRootAcceptedFile() throws {
        try withTemporaryDirectory { directory in
            let paths = ["README.md", "CHANGELOG.md", "xcmutate.accepted.json", "docs/ci.md", "docs/a/b.md",
                         "changelog.d/319.md", "changelog.d/a/319.md", "Sources/README.md", "docs/ci.txt", "docs.md",
                         "Fixtures/case.md", "Package.swift", "Shop/xcmutate.accepted.json", "readme.md", "docs/",
                         ".github/workflows/ci.yml", "xcmutate.yml", "changelog.d/README.txt"]
            let list = String(decoding: try JSONEncoder().encode(paths), as: UTF8.self)
            let result = try Self.python("print(json.dumps([p for p in json.loads(\(String(reflecting: list))) if module.is_companion(p)]))",
                                         in: directory)
            #expect(result.status == 0, "\(result.output)")
            #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == """
                ["README.md", "CHANGELOG.md", "xcmutate.accepted.json", "docs/ci.md", "docs/a/b.md", "changelog.d/319.md"]
                """)
        }
    }

    /// Both ends of a rename count; a companion's path that is a symbolic link at either end does not.
    @Test func classifiesRenamesAcrossTheBoundaryAndSymbolicLinks() throws {
        try withTemporaryDirectory { directory in
            try Self.git(directory, "init", "-q", "-b", "main")
            try Self.write("# A", "README.md", in: directory)
            try Self.write("# G", "docs/guide.md", in: directory)
            try Self.write("# H", "docs/how.md", in: directory)
            try Self.write("final class T {}\n", "Tests/T.swift", in: directory)
            try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("docs/link.md").path,
                                                       withDestinationPath: "guide.md")
            try Self.git(directory, "add", "-A")
            try Self.git(directory, "commit", "-qm", "base")
            try Self.write("final class T { func t() {} }\n", "Tests/T.swift", in: directory)
            try Self.write("# A\nMore", "README.md", in: directory)
            try Self.git(directory, "mv", "docs/guide.md", "docs/guide2.md")
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("notes"), withIntermediateDirectories: true)
            try Self.git(directory, "mv", "docs/how.md", "notes/how.md")
            try FileManager.default.removeItem(at: directory.appendingPathComponent("docs/link.md"))
            try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("docs/link.md").path,
                                                       withDestinationPath: "guide2.md")
            try Self.git(directory, "add", "-A")
            try Self.git(directory, "commit", "-qm", "head")
            let result = try Self.python("""
                swift, companions, other = module.classify(module.changed_files("HEAD~1"))
                print(json.dumps([sorted(swift), sorted(companions), sorted(other)]))
                """, in: directory)
            #expect(result.status == 0, "\(result.output)")
            #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == """
                [["Tests/T.swift"], ["README.md", "docs/guide.md", "docs/guide2.md", "docs/how.md"], ["docs/link.md", "notes/how.md"]]
                """)
        }
    }

    @Test func listsAddedRemovedAndRewordedKeysAndIgnoresTimestampsAndLocations() throws {
        try withTemporaryDirectory { directory in
            let base = Self.accepted([("a", "same", "2026-01-01"), ("b", "old reason", "2026-01-01"), ("c", "gone", "2026-01-01")])
            let head = Self.accepted([("a", "same", "2026-02-02"), ("b", "new reason", "2026-01-01"), ("d", "new", "2026-02-02")])
                .replacingOccurrences(of: "\"key\": \"a\"", with: "\"key\": \"a\", \"location\": \"A.swift:2:1 + -> -\"")
            let result = try Self.python("""
                print(json.dumps(module.accepted_changes(\(String(reflecting: base)), \(String(reflecting: head))), sort_keys=True))
                print(json.dumps(module.accepted_changes(None, \(String(reflecting: head)))["added"]))
                assert module.accepted_changes('{"accepted": [{"acceptedAt": "t", "key": "a", "reason": "r"}], "version": 1}', \(String(reflecting: head)))
                print(json.dumps(module.accepted_changes(\(String(reflecting: base)), None)["removed"]))
                """, in: directory)
            #expect(result.status == 0, "\(result.output)")
            let lines = result.output.split(separator: "\n").map(String.init)
            #expect(lines.first == """
                {"added": [{"key": "d", "reason": "new"}], "reasonChanged": [{"after": "new reason", "before": "old reason", "key": "b"}], "removed": [{"key": "c", "reason": "gone"}]}
                """)
            #expect(lines.dropFirst().first?.components(separatedBy: "\"key\"").count == 4, "\(result.output)")
            #expect(lines.dropFirst(2).first?.components(separatedBy: "\"key\"").count == 4, "\(result.output)")
        }
    }

    /// A file that the tool could not read, keys of two schemes, or one key with two reasons: no comparison.
    @Test func refusesAcceptedFilesThatCannotBeReconciled() throws {
        try withTemporaryDirectory { directory in
            let good = Self.accepted([("a", "r", "t")])
            let cases = ["{\"accepted\": [", "[]", "{\"accepted\": []}",
                         "{\"accepted\": [{\"key\": \"a\", \"reason\": \"r\"}], \"version\": 1}",
                         Self.accepted([("a", "r", "t"), ("a", "s", "t")]), Self.accepted([("a", "r", "t")], keyVersion: 2),
                         Self.accepted([("a\\n::error::x", "r", "t"), ("a\\n::error::x", "s", "t")]),
                         "{\"accepted\": [{\"acceptedAt\": \"t\", \"key\": \"k\", \"reason\": \"r\", \"location\": 0}], \"version\": 1}",
                         "{\"accepted\": [], \"version\": 1e300}"]
            for text in cases {
                let result = try Self.python("""
                    try:
                        module.accepted_changes(\(String(reflecting: good)), \(String(reflecting: text)))
                        print("accepted")
                    except module.Incomplete as error:
                        print("incomplete:", error)
                    """, in: directory)
                #expect(result.output.hasPrefix("incomplete: "), "\(text): \(result.output)")
                #expect(result.output.split(separator: "\n").count == 1, "\(text): \(result.output)")
            }
        }
    }

    /// Both runs read the entries that both ends accept, from one file outside the checkout; the empty policy when
    /// the base has none. --accepted in args is kept, unless it names the root file that the pull request changes.
    @Test func choosesThePolicyOfTheMergeBase() throws {
        try withTemporaryDirectory { directory in
            let repository = directory.appendingPathComponent("repo")
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
            try Self.git(repository, "init", "-q", "-b", "main")
            try Self.write("final class T {}\n", "Tests/T.swift", in: repository)
            try Self.git(repository, "add", "-A")
            try Self.git(repository, "commit", "-qm", "base")
            try Self.write(Self.accepted([("a", "r", "t")]), "xcmutate.accepted.json", in: repository)
            try Self.git(repository, "add", "-A")
            try Self.git(repository, "commit", "-qm", "accept")
            try Self.write(Self.accepted([("a", "r", "t"), ("b", "s", "t")]), "xcmutate.accepted.json", in: repository)
            try Self.git(repository, "commit", "-qam", "accept more")
            let policies = directory.appendingPathComponent("policies").path
            let result = try Self.python("""
                def policy(base, args="", companions=("xcmutate.accepted.json",)):
                    try:
                        path, label, changes = module.acceptance_policy(base, {"companions": list(companions)},
                                                                        {"INPUT_ARGS": args}, \(String(reflecting: policies)))
                    except module.Incomplete as error:
                        return "incomplete"
                    text = open(path).read() if path and os.path.exists(path) else None
                    return [path, label, changes and {k: len(v) for k, v in changes.items()}, text and json.loads(text)]
                print(json.dumps(policy("HEAD~2")))
                print(json.dumps(policy("HEAD~1")))
                print(json.dumps(policy("HEAD~1", "--accepted\\nxcmutate.accepted.json")))
                print(json.dumps(policy("HEAD~1", "--accepted=other.json")))
                print(json.dumps(policy("HEAD~1", companions=())))
                print(json.dumps(policy("HEAD~1", "--root\\nSub")))
                outcomes = []
                for env in ({"INPUT_PROFILE": "ci"}, {"INPUT_ARGS": "--profile\\nci"}, {"INPUT_ARGS": "--config=c.yml"},
                            {"INPUT_ARGS": "--fail-on-survived"}, {"INPUT_ARGS": "--fail-under\\n80"},
                            {"INPUT_ARGS": "--baseline\\nmain.json"}):
                    try:
                        module.acceptance_policy("HEAD~1", {"companions": ["xcmutate.accepted.json"]}, env, "x")
                        outcomes.append("compared")
                    except module.Incomplete:
                        outcomes.append("incomplete")
                print(json.dumps("incomplete" if set(outcomes) == {"incomplete"} else outcomes))
                """, in: repository)
            #expect(result.status == 0, "\(result.output)")
            let lines = result.output.split(separator: "\n").map(String.init)
            #expect(lines.count == 7, "\(result.output)")
            guard lines.count == 7 else { return }
            let path = "\(policies)/xcmutate.accepted.json"
            #expect(lines[0] == """
                ["\(path)", "0 that `xcmutate.accepted.json` accepts both at the merge base and in this pull request, which changes it", {"added": 2, "removed": 0, "reasonChanged": 0}, {"accepted": [], "version": 1}]
                """)
            #expect(lines[1].hasPrefix("[\"\(path)\", \"1 that `xcmutate.accepted.json` accepts both at the merge base and in this pull request, which changes it\", {\"added\": 1, \"removed\": 0, \"reasonChanged\": 0}, {\"accepted\": [{\"acceptedAt\": \"t\", \"key\": \"a\""), "\(lines[1])")
            #expect(lines[2] == "\"incomplete\"")
            // An absolute path in the checkout (realpath: /private/var for /var on macOS)
            #expect(lines[3].hasPrefix("[\"/") && lines[3].hasSuffix("""
                /repo/other.json", "the file given with --accepted in args (`other.json`), the same for both runs", {"added": 1, "removed": 0, "reasonChanged": 0}, null]
                """), "\(lines[3])")
            #expect(lines[5] == "\"incomplete\"")
            #expect(lines[6] == "\"incomplete\"")
            #expect(lines[4].hasPrefix("[null, \"`xcmutate.accepted.json` if there is one, which this pull request does not change\", null, null]"), "\(lines[4])")
        }
    }

    /// An accepted key with an empty reason is listed; --accepted and its value leave the args, the rest stays.
    @Test func listsEmptyReasonsAndRemovesOnlyTheAcceptedOption() throws {
        try withTemporaryDirectory { directory in
            let result = try Self.python("""
                changes = {"added": [{"key": "k", "reason": ""}], "removed": [], "reasonChanged": [{"key": "r", "before": "a", "after": "b"}]}
                text = module.acceptance_summary("policy", changes, ["README.md", "xcmutate.accepted.json"])
                text += module.acceptance_summary("p", {"added": [{"key": "m", "reason": "@team **ok** <b>"}], "removed": [], "reasonChanged": []}, [])
                print("`k`: ``" in text and "`m`: `@team **ok** <b>`" in text, "a → b" in text, "`README.md`" in text, "`xcmutate.accepted.json`." in text)
                print(repr(module.without_argument("--only\\nx\\n--accepted\\na b.json\\n--accepted=c\\n--verbose", "--accepted")))
                """, in: directory)
            #expect(result.status == 0, "\(result.output)")
            #expect(result.output == "True True True False\n'--only\\nx\\n--verbose\\n'\n", "\(result.output)")
        }
    }

    /// A gate in xcmutate.yml, which the comparison does not clear, would judge with the merge base's accepted
    /// mutants: no comparison then. Other keys of the file do not stop it.
    @Test func refusesTheBasePolicyWhenTheConfigFileHasAGate() throws {
        try withTemporaryDirectory { directory in
            try Self.git(directory, "init", "-q", "-b", "main")
            try Self.write("run:\n  scheme: App\n", "xcmutate.yml", in: directory)
            try Self.git(directory, "add", "-A")
            try Self.git(directory, "commit", "-qm", "base")
            try Self.write(Self.accepted([("a", "r", "t")]), "xcmutate.accepted.json", in: directory)
            try Self.git(directory, "add", "-A")
            try Self.git(directory, "commit", "-qm", "accept")
            let call = """
                try:
                    module.acceptance_policy("HEAD~1", {"companions": ["xcmutate.accepted.json"]}, {}, "policies")
                    print("compared")
                except module.Incomplete as error:
                    print("incomplete:", error)
                """
            #expect(try Self.python(call, in: directory).output == "compared\n")
            try Self.write("run:\n  scheme: App\n  failOnSurvived: true\nprofiles:\n  pr:\n    failUnder: 80\n", "xcmutate.yml", in: directory)
            try Self.git(directory, "commit", "-qam", "gate")
            let result = try Self.python(call, in: directory)
            #expect(result.output.hasPrefix("incomplete: xcmutate.yml names a gate"), "\(result.output)")
            try Self.git(directory, "rm", "-q", "xcmutate.yml")
            try Self.write("{\"run\": {\"failUnder\": 80}}\n", "xcmutate.config.json", in: directory)
            try Self.git(directory, "add", "-A")
            try Self.git(directory, "commit", "-qm", "json")
            let json = try Self.python(call, in: directory)
            #expect(json.output.hasPrefix("incomplete: xcmutate.config.json names a gate"), "\(json.output)")
            // A config file that a step wrote before the action, which git does not track
            try Self.git(directory, "rm", "-q", "xcmutate.config.json")
            try Self.git(directory, "commit", "-qm", "no config")
            #expect(try Self.python(call, in: directory).output == "compared\n")
            try Self.write("run:\n  failUnder: 80\n", "xcmutate.yml", in: directory)
            let untracked = try Self.python(call, in: directory)
            #expect(untracked.output.hasPrefix("incomplete: xcmutate.yml names a gate"), "\(untracked.output)")
        }
    }

    /// Gates set in the run object of the config file count, also in flow style beside apostrophes and through a
    /// merge key; without a top-level run line the whole file is searched. Gates of other profiles, the
    /// commented-out gates and the `_gateExamples` that `xcmutate init` writes do not count. A path with a control
    /// character is no companion, and a path in a reason is quoted on one line.
    @Test func findsOnlyGatesThatAreSetAndEscapesPaths() throws {
        try withTemporaryDirectory { directory in
            let result = try Self.python("""
                yaml = "run:\\n  scheme: App\\n  # no gate is chosen\\n  # failOnSurvived: true\\n  note: failUnder 3\\n"
                print(module.names_gate("xcmutate.yml", yaml), module.names_gate("xcmutate.yml", yaml + "  failUnder: 80\\n"),
                      module.names_gate("xcmutate.yaml", "profiles: {pr: {failOnSurvived: true}}"),
                      module.names_gate("xcmutate.yml", "run:\\n  \\"stopWhenGateDecided\\": true  # x"),
                      module.names_gate("xcmutate.yml", "run: {scheme: Bob's App, failUnder: 80, note: Ann's}"))
                print(module.names_gate("xcmutate.yml", "run:\\n  scheme: App\\nprofiles:\\n  nightly:\\n    failUnder: 80\\n"),
                      module.names_gate("xcmutate.yml", "defaults: &d\\n  failUnder: 80\\nrun:\\n  <<: *d\\n"),
                      module.names_gate("xcmutate.config.json", '{"run": {}, "profiles": {"nightly": {"failUnder": 80}}}'))
                print(module.names_gate("xcmutate.config.json", '{"profiles": {"pr": {"_gateExamples": {"failOnSurvived": true}}}}'),
                      module.names_gate("xcmutate.config.json", '{"run": {"failUnder": 80}}'),
                      module.names_gate("xcmutate.config.json", '{"run": '))
                print(module.is_companion("docs/a\\n::error::x.md"), module.code("docs/a\\n::error::x.md"),
                      module.names_gate("xcmutate.yml", "{run: {failOnSurvived: true}}"),
                      module.names_gate("xcmutate.yml", "\\ufeffrun:\\n  failUnder: 80\\n"))
                """, in: directory)
            #expect(result.status == 0, "\(result.output)")
            #expect(result.output == "False True True True True\nFalse True False\nFalse True True\nFalse `docs/a ::error::x.md` True True\n", "\(result.output)")
        }
    }

    /// A key that the pull request removes is not accepted in either run, nor one that it adds; the keys of both
    /// ends keep the entry of the merge base.
    @Test func acceptsInBothRunsOnlyTheKeysOfBothEnds() throws {
        try withTemporaryDirectory { directory in
            let repository = directory.appendingPathComponent("repo")
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
            try Self.git(repository, "init", "-q", "-b", "main")
            try Self.write(Self.accepted([("a", "old", "t"), ("b", "r", "t")]), "xcmutate.accepted.json", in: repository)
            try Self.git(repository, "add", "-A")
            try Self.git(repository, "commit", "-qm", "base")
            try Self.write(Self.accepted([("a", "new", "u"), ("c", "r", "t")]), "xcmutate.accepted.json", in: repository)
            try Self.git(repository, "commit", "-qam", "head")
            let policies = directory.appendingPathComponent("policies").path
            let result = try Self.python("""
                path, label, changes = module.acceptance_policy("HEAD~1", {"companions": ["xcmutate.accepted.json"]}, {}, \(String(reflecting: policies)))
                print(json.dumps([(e["key"], e["reason"]) for e in json.load(open(path))["accepted"]]), label.split(" ")[0])
                """, in: repository)
            #expect(result.output == "[[\"a\", \"old\"]] 1\n", "\(result.output)")
        }
    }

    /// YAML that spells a key in a way a search of names may not see (an explicit key, an escape, a flow mapping of
    /// run continued below its line) counts as a gate.
    @Test func countsUnusualYAMLAsAGate() throws {
        try withTemporaryDirectory { directory in
            let result = try Self.python("""
                print(module.names_gate("xcmutate.yml", "run:\\n  ? failUnder\\n  : 80\\n"),
                      module.names_gate("xcmutate.yml", "run:\\n  \\"fail\\\\u0055nder\\": 80\\n"),
                      module.names_gate("xcmutate.yml", "run: {scheme: App,\\nfailUnder: 80}\\nprofiles: {}\\n"),
                      module.names_gate("xcmutate.yml", "run:\\n  scheme: App\\n"),
                      module.names_gate("xcmutate.yml", "run:\\n  {scheme: App,\\nfailOnSurvived: true}\\n"))
                env = {"INPUT_ARGS": "--accepted\\n\\nci/a.json\\n--accepted=ci/b.json\\n"}
                print(module.argument(env, "--accepted"), repr(module.without_argument(env["INPUT_ARGS"] + "--verbose\\n", "--accepted")))
                try:
                    module.acceptance_policy("x", {"companions": []}, {"INPUT_ARGS": "--accepted="}, "p")
                except module.Incomplete as error:
                    print("incomplete:", error)
                """, in: directory)
            #expect(result.output == "True True True False True\nci/b.json '--verbose\\n'\nincomplete: args give --accepted without a file\n", "\(result.output)")
        }
    }

    /// What the tool reads is read: a null location, a version written as 1.0, a byte order mark. With --accepted in
    /// args, the gates do not stop the comparison: neither run reads the root file.
    @Test func readsWhatTheToolReadsAndLetsTheFileOfArgsBeJudgedByTheGates() throws {
        try withTemporaryDirectory { directory in
            try Self.git(directory, "init", "-q", "-b", "main")
            try Self.write("run:\n  failUnder: 80\n", "xcmutate.yml", in: directory)
            try Self.git(directory, "add", "-A")
            try Self.git(directory, "commit", "-qm", "base")
            try Self.write("\u{FEFF}{\"accepted\": [{\"acceptedAt\": \"t\", \"key\": \"a\", \"location\": null, \"reason\": \"r\"}], \"version\": 1.0}",
                           "xcmutate.accepted.json", in: directory)
            try Self.git(directory, "add", "-A")
            try Self.git(directory, "commit", "-qm", "accept")
            let result = try Self.python("""
                print(module.accepted_changes(None, open("xcmutate.accepted.json", encoding="utf-8").read())["added"][0]["key"])
                path, label, changes = module.acceptance_policy("HEAD~1", {"companions": ["xcmutate.accepted.json"]},
                                                                {"INPUT_ARGS": "--accepted=other.json\\n--fail-on-survived", "INPUT_PROFILE": "ci"}, "p")
                print(path.endswith("/other.json"), len(changes["added"]))
                try:
                    module.acceptance_policy("HEAD~1", {"companions": ["xcmutate.accepted.json"]}, {}, "p")
                except module.Incomplete as error:
                    print("incomplete:", str(error).split(" ")[0])
                """, in: directory)
            #expect(result.output == "a\nTrue 1\nincomplete: xcmutate.yml\n", "\(result.output)")
        }
    }

    /// The comment and the job summary give, under the key of a lost detection, the tests that failed on it in the run
    /// with the tests of the base branch, and under an added one the tests that fail on it now (#487). Names are code,
    /// the hint is escaped, long lists are cut, and a comparison.json written before the fields gives only the key.
    @Test func detectionsNameTheTestsThatFailedOnThemAndOlderResultsGiveTheKeys() throws {
        try withTemporaryDirectory { directory in
            let result = #"""
                {"counts": {"added": 1, "lost": 4}, "problems": [], "entries": [
                 {"key": "Sources/Price.swift::Price.minimum::boundary::1", "file": "Sources/Price.swift", "line": 42,
                  "before": "Killed", "after": "Survived", "outcome": "lost", "killedBy": [],
                  "beforeKilledBy": ["PriceTests/test_min*[x]()", "A/b()", "C/d()", "E/f()"], "operator": "boundary",
                  "original": ">=", "replacement": ">",
                  "hint": "Test the exact boundary and assert on the result: for example min_price = 5_000, where `>=` and `>` differ."},
                 {"key": "k2", "file": "S.swift", "line": 1, "before": "Timeout", "after": "Survived", "outcome": "lost",
                  "killedBy": [], "beforeKilledBy": [], "original": "x()", "replacement": ""},
                 {"key": "k3", "file": "S.swift", "line": 2, "before": "Survived", "after": "Killed", "outcome": "added",
                  "killedBy": ["T/`odd`()"]},
                 {"key": "k4", "file": "S.swift", "line": 3, "before": "Killed", "after": "Survived", "outcome": "lost", "killedBy": []},
                 {"key": "k5", "file": "S.swift", "line": 4, "before": "Crash", "after": "Survived", "outcome": "lost", "killedBy": [],
                  "beforeKilledBy": ["CartTests/testC()"], "beforeReused": true, "original": "\#(String(repeating: "x", count: 130))", "replacement": ""}]}
                """#
            let done = try Self.python("print(module.summary(json.loads(\(String(reflecting: result)))), end='')", in: directory)
            #expect(done.status == 0, "\(done.output)")
            let text = done.output
            #expect(text.contains("""
                - `Sources/Price.swift::Price.minimum::boundary::1`
                  - `Sources/Price.swift:42` · `>=` → `>`
                  - Before, `PriceTests/test_min*[x]()`, `A/b()`, `C/d()` and 1 more in comparison.json failed on this mutation. After, the tests that ran passed with it (Survived).
                  - Test the exact boundary and assert on the result: for example min\\_price = 5\\_000, where `>=` and `>` differ.
                - `k2`
                  - `S.swift:1` · `x()` → (nothing)
                  - Before, the run detected it (Timeout) without naming a failing test. After, the tests that ran passed with it (Survived).
                - `k4`
                  - `S.swift:3`

                """), "\(text)")
            #expect(text.contains("- `k3`\n  - `S.swift:2`\n  - Now `T/'odd'()` failed on this mutation.\n"), "\(text)")
            #expect(text.contains("That does not show which edit lost the detection"), "\(text)")
            #expect(text.contains("- `k5`\n  - `S.swift:4` · `\(String(repeating: "x", count: 117))...` → (nothing)\n  - Before, the test process crashed in `CartTests/testC()` (Crash) (taken over from an earlier run by `--reuse`: this run did not run the mutation). After, the tests that ran passed with it (Survived).\n"), "\(text)")
            #expect(text.contains("**Detected before, not now: 4**") && text.contains("**Detected now, not before: 1**"), "\(text)")
            // NotReached after the change: not run, which is not a run in which the tests passed
            let notReached = try Self.python("""
                print(module.evidence({"key": "k", "file": "a.swift", "line": 1, "outcome": "lost", "before": "Killed",
                                       "after": "NotReached", "beforeKilledBy": ["T/t()"]})[1])
                """, in: directory)
            #expect(notReached.output == "Before, `T/t()` failed on this mutation. After, no test that ran reached it (NotReached), so it was not run.\n", "\(notReached.output)")
            // A run that did not name every failed test says so (#633)
            let incomplete = try Self.python("""
                print(module.evidence({"key": "k", "file": "a.swift", "line": 1, "outcome": "added", "before": "Survived",
                                       "after": "Killed", "killedBy": ["T/t()"], "killedByIncomplete": True})[1])
                print(module.evidence({"key": "k", "file": "a.swift", "line": 1, "outcome": "lost", "before": "Killed",
                                       "after": "Survived", "beforeKilledBy": [], "beforeKilledByIncomplete": True})[1])
                """, in: directory)
            #expect(incomplete.output == "Now `T/t()` failed on this mutation, and failed tests that are not named.\nBefore, the run detected it (Killed) without naming a failing test (it did not name every failed test). After, the tests that ran passed with it (Survived).\n", "\(incomplete.output)")
            let markdown = try Self.python("print(module.markdown('a*b_c [d](e) <f> | `x*y` odd ` tick'))", in: directory)
            #expect(markdown.output.trimmingCharacters(in: .newlines) == #"a\*b\_c \[d\](e) \<f\> \| 'x\*y' odd ' tick"#, "\(markdown.output)")
        }
    }
}
