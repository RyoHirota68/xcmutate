import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `xcmutate plan`, run as the built executable on small repositories: what it selects (compared with `list`, which
/// goes through the same selection), the questions it asks instead of guessing, the command it offers (accepted by
/// the parser of `run`), and that it changes nothing and starts no build, test or `--prepare`.
@Suite(.serialized) struct PlanCommandTests {
    static var available: Bool { CommandLineTests.available }

    struct Output {
        var status: Int32
        var stdout: String
        var stderr: String

        /// The plan of `--format json`: standard output must be one JSON object and nothing else.
        func plan() throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: Data(stdout.utf8)) as? [String: Any], "not one JSON object: \(stdout)\n\(stderr)")
        }
    }

    private func xcmutate(_ arguments: [String], in directory: URL, environment: [String: String]? = nil) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try #require(CommandLineTests.executable))
        process.arguments = arguments
        process.currentDirectoryURL = directory
        if let environment { process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 } }
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        // Both read to the end before waiting: a full pipe would block the process
        nonisolated(unsafe) var errData = Data()
        let reader = Thread { errData = err.fileHandleForReading.readDataToEndOfFile() }
        reader.start()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        while !reader.isFinished { Thread.sleep(forTimeInterval: 0.01) }
        return Output(status: process.terminationStatus, stdout: String(decoding: outData, as: UTF8.self), stderr: String(decoding: errData, as: UTF8.self))
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let result = try #require(runProcess("/usr/bin/git", ["-C", directory.path, "-c", "user.email=test@example.com", "-c", "user.name=Test",
                                                               "-c", "commit.gpgsign=false"] + arguments))
        try #require(result.status == 0, "git \(arguments.joined(separator: " ")): \(result.output)")
        return result.output
    }

    private func write(_ text: String, _ path: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    static let function = "func keep(_ a: Int) -> Bool {\n    return a == 0\n}\n"
    static let added = "func added(_ a: Int) -> Bool {\n    return a > 1\n}\n"

    /// A committed repository: a package (at `package`, relative to the repository) with `Sources/Lib/A.swift`,
    /// `B.swift` and `Gen.swift` and a test file, and the files of `extra`.
    private func withRepository(name: String = "repo", package: String = ".", extra: [String: String] = [:], _ body: (URL) throws -> Void) throws {
        try withTemporaryDirectory("xcmutate-plan") { parent in
            let directory = parent.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try git(["init", "-q", "."], in: directory)
            let prefix = package == "." ? "" : package + "/"
            try write("// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: \"Lib\", targets: [.target(name: \"Lib\"), .testTarget(name: \"LibTests\", dependencies: [\"Lib\"])])\n",
                      prefix + "Package.swift", in: directory)
            for file in ["A", "B", "Gen"] { try write(Self.function, prefix + "Sources/Lib/\(file).swift", in: directory) }
            try write("import XCTest\n@testable import Lib\nfinal class ATests: XCTestCase {\n    func testKeep() { XCTAssertTrue(keep(0)) }\n}\n",
                      prefix + "Tests/LibTests/ATests.swift", in: directory)
            for (path, text) in extra { try write(text, path, in: directory) }
            try git(["add", "-A"], in: directory)
            try git(["commit", "-q", "-m", "init"], in: directory)
            try body(directory)
        }
    }

    private func append(_ text: String, to path: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(path)
        try (try String(contentsOf: url, encoding: .utf8) + text).write(to: url, atomically: true, encoding: .utf8)
    }

    /// The keys that `list --since <ref> --keys` prints, the same selection without a plan.
    private func listedKeys(_ arguments: [String], in directory: URL) throws -> [String] {
        let result = try xcmutate(["list", "--keys"] + arguments, in: directory)
        try #require(result.status == 0, "\(result.stdout)\(result.stderr)")
        // The key follows two spaces (it may hold one: a path with a space)
        return result.stdout.split(separator: "\n").filter { $0.contains(": [") }.compactMap { $0.components(separatedBy: "  ").last }
    }

    /// Staged, unstaged and untracked changes are planned as `list` selects them; a changed test file and a file of
    /// `exclude` are named as not mutated; standard output is the JSON alone; the command is the one typed, without
    /// the options of plan, and the parser of run takes it.
    @Test(.enabled(if: available)) func aPlanSelectsTheMutantsOfListAndOffersTheRun() throws {
        try withRepository(extra: ["xcmutate.yml": "exclude:\n  - Sources/Lib/Gen.swift\n"]) { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            try git(["add", "Sources/Lib/A.swift"], in: directory)                          // staged
            try append(Self.added, to: "Sources/Lib/B.swift", in: directory)                // unstaged
            try write(Self.added, "Sources/Lib/C.swift", in: directory)                     // untracked
            try append(Self.added, to: "Sources/Lib/Gen.swift", in: directory)              // excluded by the config file
            try append("\n", to: "Tests/LibTests/ATests.swift", in: directory)              // a test

            let typed = ["--since", "HEAD", "--package", ".", "--runner", "swiftpm"]
            let result = try xcmutate(["plan", "--format", "json"] + typed, in: directory)
            #expect(result.status == 0, "\(result.stdout)\(result.stderr)")
            let plan = try result.plan()
            #expect(plan["planVersion"] as? Int == 1)
            #expect(plan["status"] as? String == "ready")
            let files = try #require(plan["files"] as? [String: Any])
            #expect(files["mutated"] as? [String] == ["Sources/Lib/A.swift", "Sources/Lib/B.swift", "Sources/Lib/C.swift"])
            let counts = try #require(files["excludedCounts"] as? [String: Int])
            #expect(counts["test-code"] == 1 && counts["config-exclude"] == 1, "\(counts)")
            let mutants = try #require(plan["mutants"] as? [String: Any])
            let keys = try #require(mutants["selectedKeys"] as? [String])
            #expect(!keys.isEmpty)
            #expect(Set(keys) == Set(try listedKeys(["--since", "HEAD"], in: directory)))
            #expect(mutants["selected"] as? Int == keys.count && mutants["candidates"] as? Int == keys.count)
            let run = try #require(plan["run"] as? [String: Any])
            let arguments = try #require(run["arguments"] as? [String])
            #expect(arguments == ["xcmutate", "run"] + typed)
            #expect(run["commandLine"] as? String == "xcmutate run --since HEAD --package . --runner swiftpm")
            // The same plan with --json, and as text for people
            #expect(try xcmutate(["plan", "--json"] + typed, in: directory).plan()["run"] != nil)
            let text = try xcmutate(["plan"] + typed, in: directory)
            #expect(text.status == 0)
            #expect(text.stdout.contains("Run:\n  xcmutate run --since HEAD --package . --runner swiftpm\n"), "\(text.stdout)")

            // The parser of run takes the command (a fake `swift` makes the build fail: exit 2, not a usage error)
            let bin = directory.deletingLastPathComponent().appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try writeExecutable("#!/bin/sh\nexit 1\n", to: bin.appendingPathComponent("swift"))
            let work = directory.deletingLastPathComponent().appendingPathComponent("work").path
            let started = try xcmutate(Array(arguments.dropFirst()) + ["--work-dir", work, "--no-caffeinate"], in: directory,
                                       environment: ["PATH": bin.path + ":/usr/bin:/bin"])
            #expect(started.status == 2, "\(started.stdout)\(started.stderr)")
            #expect(!started.stderr.contains("Usage:"), "\(started.stderr)")
        }
    }

    /// A package in a subdirectory with a space in its name, in a repository whose path has one too: only its files,
    /// and its path as one argument of the command.
    @Test(.enabled(if: available)) func aNestedPackageWithSpacesInItsPath() throws {
        try withRepository(name: "the repo", package: "My Package", extra: ["Sources/Other.swift": Self.function]) { directory in
            try append(Self.added, to: "My Package/Sources/Lib/A.swift", in: directory)
            try append(Self.added, to: "Sources/Other.swift", in: directory)
            let plan = try xcmutate(["plan", "--json", "--since", "HEAD", "--package", "My Package", "--runner", "swiftpm"], in: directory).plan()
            #expect(plan["status"] as? String == "ready", "\(plan)")
            let files = try #require(plan["files"] as? [String: Any])
            #expect(files["mutated"] as? [String] == ["My Package/Sources/Lib/A.swift"])
            #expect(files["packageDirectory"] as? String == "My Package")
            let run = try #require(plan["run"] as? [String: Any])
            #expect(run["arguments"] as? [String] == ["xcmutate", "run", "--since", "HEAD", "--package", "My Package", "--runner", "swiftpm"])
            #expect(run["commandLine"] as? String == "xcmutate run --since HEAD --package 'My Package' --runner swiftpm")
            #expect(Set(try #require((plan["mutants"] as? [String: Any])?["selectedKeys"] as? [String]))
                    == Set(try listedKeys(["--since", "HEAD", "--package", "My Package"], in: directory)))
        }
    }

    /// No base: a question, never the whole repository. A base that git does not know, a diff of tests only and an
    /// empty diff are said as such, without a command.
    @Test(.enabled(if: available)) func aMissingBaseOrAnEmptyDiffIsNeverAWholeRun() throws {
        try withRepository { directory in
            let swiftpm = ["--package", ".", "--runner", "swiftpm"]
            let noBase = try xcmutate(["plan", "--json"] + swiftpm, in: directory)
            #expect(noBase.status == 3)
            let plan = try noBase.plan()
            #expect(plan["status"] as? String == "needsInput")
            #expect(plan["files"] == nil && plan["mutants"] == nil && plan["run"] == nil)
            #expect((plan["questions"] as? [[String: Any]])?.first?["kind"] as? String == "base")

            let unknown = try xcmutate(["plan", "--json", "--since", "no-such-branch"] + swiftpm, in: directory)
            #expect(unknown.status == 3)
            let questions = try #require(try unknown.plan()["questions"] as? [[String: Any]])
            #expect(questions.contains { $0["kind"] as? String == "base" && ($0["question"] as? String)?.contains("git knows no commit") == true }, "\(questions)")

            let empty = try xcmutate(["plan", "--json", "--since", "HEAD"] + swiftpm, in: directory)
            #expect(empty.status == 4, "\(empty.stdout)\(empty.stderr)")
            #expect(try empty.plan()["status"] as? String == "noCandidates")
            #expect(try empty.plan()["run"] == nil)

            try append("\n" + Self.added.replacingOccurrences(of: "func", with: "private func"), to: "Tests/LibTests/ATests.swift", in: directory)
            let tests = try xcmutate(["plan", "--json", "--since", "HEAD"] + swiftpm, in: directory)
            #expect(tests.status == 4)
            let files = try #require(try tests.plan()["files"] as? [String: Any])
            #expect((files["mutated"] as? [String])?.isEmpty == true)
            #expect((files["excludedCounts"] as? [String: Int])?["test-code"] == 1)
        }
    }

    /// The config file's options and a profile, with their sources; the base of the command line over the profile's.
    /// The command keeps --profile, so that run reads the same file.
    @Test(.enabled(if: available)) func aProfileIsOverriddenByTheBaseOfTheCommandLine() throws {
        let config = "run:\n  package: .\n  runner: swiftpm\nprofiles:\n  pr:\n    since: no-such-branch\n    maxMutants: 50\n"
        try withRepository(extra: ["xcmutate.yml": config]) { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            let result = try xcmutate(["plan", "--json", "--profile", "pr", "--since", "HEAD"], in: directory)
            #expect(result.status == 0, "\(result.stdout)\(result.stderr)")
            let plan = try result.plan()
            let base = try #require(plan["base"] as? [String: Any])
            #expect(base["ref"] as? String == "HEAD" && base["source"] as? String == "command line")
            let settings = try #require(plan["settings"] as? [[String: String]])
            #expect(settings.contains { $0["option"] == "--runner" && $0["source"] == "config" })
            #expect(settings.contains { $0["option"] == "--max-mutants" && $0["value"] == "50" && $0["source"] == "profile pr" })
            #expect((plan["run"] as? [String: Any])?["arguments"] as? [String] == ["xcmutate", "run", "--profile", "pr", "--since", "HEAD"])
            // Without the command line's base the profile's is used, and git does not know it
            let profileBase = try xcmutate(["plan", "--json", "--profile", "pr"], in: directory)
            #expect(profileBase.status == 3)
            #expect(try (profileBase.plan()["questions"] as? [[String: Any]])?.first?["kind"] as? String == "base")
        }
    }

    /// Nothing is built, tested, prepared or written: fake `swift`, `xcodebuild` and `xcrun` on the path record any
    /// call, `--prepare` would create a file, and the checkout, the home directory and the temporary directory are
    /// compared before and after.
    @Test(.enabled(if: available)) func planningChangesNothingAndStartsNothing() throws {
        let config = "run:\n  package: .\n  runner: swiftpm\nprofiles:\n  pr:\n    since: HEAD\n"
        try withRepository(extra: ["xcmutate.yml": config]) { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            let outside = directory.deletingLastPathComponent()
            let bin = outside.appendingPathComponent("bin")
            let home = outside.appendingPathComponent("home")
            let temporary = outside.appendingPathComponent("tmp")
            let calls = outside.appendingPathComponent("calls.log")
            for directory in [bin, home, temporary] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
            for name in ["swift", "xcodebuild", "xcrun", "simctl", "xcodegen"] {
                try writeExecutable("#!/bin/sh\necho \"\(name) $*\" >> '\(calls.path)'\nexit 1\n", to: bin.appendingPathComponent(name))
            }
            func snapshot() throws -> [String] {
                let listing = (FileManager.default.enumerator(atPath: directory.path)?.allObjects as? [String] ?? []).filter { !$0.hasPrefix(".git/") && $0 != ".git" }
                return listing.sorted() + [try git(["status", "--porcelain", "--untracked-files=all"], in: directory)]
            }
            let before = try snapshot()
            let result = try xcmutate(["plan", "--json", "--profile", "pr", "--prepare", "touch PREPARED && xcodegen generate"], in: directory,
                                      environment: ["PATH": bin.path + ":/usr/bin:/bin", "HOME": home.path, "TMPDIR": temporary.path + "/"])
            #expect(result.status == 0, "\(result.stdout)\(result.stderr)")
            let plan = try result.plan()
            #expect((plan["run"] as? [String: Any])?["arguments"] as? [String]
                    == ["xcmutate", "run", "--profile", "pr", "--prepare", "touch PREPARED && xcodegen generate"])
            #expect((plan["deferred"] as? [[String: String]])?.contains { $0["setting"] == "--prepare" } == true)
            #expect(!FileManager.default.fileExists(atPath: calls.path), "\((try? String(contentsOf: calls, encoding: .utf8)) ?? "")")
            #expect(try snapshot() == before)
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty)
        }
    }

    #if os(macOS)
    /// A project: its schemes are read from its files (several are a question, never a guess), the destination is
    /// asked for; configured in the file, the plan is ready and its command is the one typed.
    @Test(.enabled(if: available)) func aProjectWithSeveralSchemesOrConfiguredInTheFile() throws {
        let schemes = "App.xcodeproj/xcshareddata/xcschemes/"
        try withRepository(extra: [schemes + "App.xcscheme": "<Scheme/>\n", schemes + "AppUITests.xcscheme": "<Scheme/>\n",
                                   "App.xcodeproj/project.pbxproj": Self.pbxproj]) { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            let ambiguous = try xcmutate(["plan", "--json", "--since", "HEAD"], in: directory)
            #expect(ambiguous.status == 3)
            let plan = try ambiguous.plan()
            #expect((plan["project"] as? [String: Any])?["kind"] as? String == "project")
            let questions = try #require(plan["questions"] as? [[String: Any]])
            #expect(questions.contains { $0["kind"] as? String == "scheme" && $0["choices"] as? [String] == ["App", "AppUITests"] }, "\(questions)")
            #expect(questions.contains { $0["kind"] as? String == "destination" })
            #expect(plan["mutants"] != nil, "the selection does not wait for the scheme")

            try write("run:\n  project: App.xcodeproj\n  scheme: App\n  destination: platform=macOS\n", "xcmutate.yml", in: directory)
            let configured = try xcmutate(["plan", "--json", "--since", "HEAD"], in: directory)
            #expect(configured.status == 0, "\(configured.stdout)\(configured.stderr)")
            #expect((try configured.plan()["run"] as? [String: Any])?["arguments"] as? [String] == ["xcmutate", "run", "--since", "HEAD"])

            // A workspace that does not exist, and that no --prepare would make
            let missing = try xcmutate(["plan", "--json", "--since", "HEAD", "--workspace", "Missing.xcworkspace", "--scheme", "App", "--destination", "platform=macOS"], in: directory)
            #expect(missing.status == 3, "\(missing.stdout)")

            // A project that git ignores is not in the run's copy: it needs --prepare
            try write("<Scheme/>", "Gen.xcodeproj/xcshareddata/xcschemes/Gen.xcscheme", in: directory)
            try write(Self.pbxproj, "Gen.xcodeproj/project.pbxproj", in: directory)
            try write("Gen.xcodeproj\n", ".gitignore", in: directory)
            let ignored = try xcmutate(["plan", "--json", "--since", "HEAD", "--project", "Gen.xcodeproj", "--destination", "platform=macOS"], in: directory)
            #expect(ignored.status == 3, "\(ignored.stdout)")
            #expect(try (ignored.plan()["questions"] as? [[String: Any]])?.contains { ($0["question"] as? String)?.contains("--prepare") == true } == true)
            let prepared = try xcmutate(["plan", "--json", "--since", "HEAD", "--project", "Gen.xcodeproj", "--destination", "platform=macOS", "--prepare", "xcodegen generate"], in: directory)
            #expect(prepared.status == 0, "\(prepared.stdout)")
            // So is a member of a workspace that git ignores (CocoaPods' Pods)
            try write("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Workspace version = \"1.0\">\n<FileRef location = \"group:App.xcodeproj\"></FileRef>\n<FileRef location = \"group:Gen.xcodeproj\"></FileRef>\n</Workspace>\n",
                      "App.xcworkspace/contents.xcworkspacedata", in: directory)
            let member = try xcmutate(["plan", "--json", "--since", "HEAD", "--workspace", "App.xcworkspace", "--scheme", "App", "--destination", "platform=macOS"], in: directory)
            #expect(member.status == 3, "\(member.stdout)")
            #expect(try (member.plan()["questions"] as? [[String: Any]])?.contains { ($0["question"] as? String)?.contains("which the workspace App.xcworkspace refers to") == true } == true)
            try FileManager.default.removeItem(at: directory.appendingPathComponent("App.xcworkspace"))
            try FileManager.default.removeItem(at: directory.appendingPathComponent(".gitignore"))
            try FileManager.default.removeItem(at: directory.appendingPathComponent("Gen.xcodeproj"))

            // One scheme in the files is taken, and said
            try FileManager.default.removeItem(at: directory.appendingPathComponent(schemes + "AppUITests.xcscheme"))
            try FileManager.default.removeItem(at: directory.appendingPathComponent("xcmutate.yml"))
            let one = try xcmutate(["plan", "--json", "--since", "HEAD", "--destination", "platform=macOS"], in: directory).plan()
            #expect(one["status"] as? String == "ready", "\(one)")
            #expect((one["run"] as? [String: Any])?["arguments"] as? [String]
                    == ["xcmutate", "run", "--project", "App.xcodeproj", "--scheme", "App", "--since", "HEAD", "--destination", "platform=macOS"])
        }
    }
    #endif

    /// The settings say what the parser of run takes from `--shared-process off` (two arguments); options that run
    /// refuses, and an accepted file that it cannot read, are questions, not "nothing to run" or "ready".
    @Test(.enabled(if: available)) func optionsAreReportedAsRunTakesThem() throws {
        try withRepository { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            let swiftpm = ["--since", "HEAD", "--package", ".", "--runner", "swiftpm"]
            for (form, value) in [(["--shared-process", "off"], "off"), (["--shared-process=auto"], "auto"), (["--shared-process"], "on")] {
                let settings = try #require(try xcmutate(["plan", "--json"] + swiftpm + form, in: directory).plan()["settings"] as? [[String: String]])
                #expect(settings.contains { $0["option"] == "--shared-process" && $0["value"] == value }, "\(form): \(settings)")
            }
            // Also while the scheme and the destination are still asked for
            let open = try xcmutate(["plan", "--json", "--since", "HEAD", "--package", ".", "--max-mutants", "0"], in: directory)
            #expect(open.status == 3, "\(open.stdout)")
            #expect(try (open.plan()["questions"] as? [[String: Any]])?.contains { ($0["question"] as? String)?.contains("--max-mutants takes a number of 1 or more") == true } == true)
            let shard = try xcmutate(["plan", "--json", "--shard", "5/3"] + swiftpm, in: directory)
            #expect(shard.status == 3, "\(shard.stdout)")
            let zero = try xcmutate(["plan", "--json", "--max-mutants", "0"] + swiftpm, in: directory)
            #expect(zero.status == 3, "\(zero.stdout)")
            #expect(try (zero.plan()["questions"] as? [[String: Any]])?.contains { ($0["question"] as? String)?.contains("--max-mutants takes a number of 1 or more") == true } == true)

            // A share of --shard without mutants is run all the same (merge needs every share's report)
            let shares = try (1...4).map { try xcmutate(["plan", "--json", "--shard", "\($0)/4"] + swiftpm, in: directory).plan() }
            #expect(shares.allSatisfy { $0["status"] as? String == "ready" }, "\(shares.map { $0["status"] ?? "" })")
            #expect(shares.compactMap { ($0["mutants"] as? [String: Any])?["selected"] as? Int }.reduce(0, +)
                    == (shares.first?["mutants"] as? [String: Any])?["candidates"] as? Int)

            // Paths that the run would refuse, files it reads before it starts, and what plan does not cover
            for extra in [["--root", "Sources", "--package", "Nope"], ["--baseline-report", "missing.json"], ["--resume"],
                          ["--work-dir", "Sources"]] {
                var arguments = ["plan", "--json", "--since", "HEAD", "--runner", "swiftpm"] + extra
                if !extra.contains("--package") { arguments += ["--package", "."] }
                let refused = try xcmutate(arguments, in: directory)
                #expect(refused.status == 3, "\(extra): \(refused.stdout)")
                #expect(try refused.plan()["run"] == nil)
            }

            // A changed file that cannot be mutated is a question, not "nothing to run"
            try write("func broken( {\n", "Sources/Lib/Broken.swift", in: directory)
            let broken = try xcmutate(["plan", "--json", "Sources/Lib/Broken.swift", "--package", ".", "--runner", "swiftpm"], in: directory)
            #expect(broken.status == 3, "\(broken.stdout)")
            #expect(try (broken.plan()["questions"] as? [[String: Any]])?.contains { $0["kind"] as? String == "files" } == true)
            try FileManager.default.removeItem(at: directory.appendingPathComponent("Sources/Lib/Broken.swift"))

            try write("{ not json", AcceptedFile.defaultName, in: directory)
            let accepted = try xcmutate(["plan", "--json"] + swiftpm, in: directory)
            #expect(accepted.status == 3, "\(accepted.stdout)")
            #expect(try accepted.plan()["run"] == nil)
        }
    }

    static let pbxproj = "// !$*UTF8*$!\n{\n\tobjects = {\n\t};\n}\n"

    /// Schemes come from the files only where they tell all of them: the shared ones (a user's scheme is not in the
    /// work copy when git ignores `xcuserdata`); a project without a shared scheme or with a local package, and a
    /// workspace with a group or a package, are not known.
    @Test func schemesAreReadFromTheFilesOnlyWhereTheyTellAll() throws {
        try withTemporaryDirectory("xcmutate-plan-schemes") { directory in
            try write("<Scheme/>", "App.xcodeproj/xcshareddata/xcschemes/App.xcscheme", in: directory)
            try write("<Scheme/>", "App.xcodeproj/xcuserdata/me.xcuserdatad/xcschemes/Mine.xcscheme", in: directory)
            try write(Self.pbxproj, "App.xcodeproj/project.pbxproj", in: directory)
            #expect(ProjectSetup.schemesInFiles(kind: "project", path: "App.xcodeproj", directory: directory) == ["App"])
            // An asset catalog is no folder reference
            try write("// !$*UTF8*$!\n{ objects = { 1 = { isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = Assets.xcassets; }; }; }\n", "App.xcodeproj/project.pbxproj", in: directory)
            #expect(ProjectSetup.schemesInFiles(kind: "project", path: "App.xcodeproj", directory: directory) == ["App"])
            try write(Self.pbxproj, "App.xcodeproj/project.pbxproj", in: directory)
            try write("<Scheme/>", "Bare.xcodeproj/xcuserdata/me.xcuserdatad/xcschemes/Bare.xcscheme", in: directory)
            try write(Self.pbxproj, "Bare.xcodeproj/project.pbxproj", in: directory)
            #expect(ProjectSetup.schemesInFiles(kind: "project", path: "Bare.xcodeproj", directory: directory) == nil)
            try write("<Scheme/>", "Local.xcodeproj/xcshareddata/xcschemes/Local.xcscheme", in: directory)
            try write("// !$*UTF8*$!\n{ objects = { 1 /* XCLocalSwiftPackageReference \"Core\" */ = { isa = XCLocalSwiftPackageReference; }; }; }\n", "Local.xcodeproj/project.pbxproj", in: directory)
            #expect(ProjectSetup.schemesInFiles(kind: "project", path: "Local.xcodeproj", directory: directory) == nil)
            try write("<Scheme/>", "Folder.xcodeproj/xcshareddata/xcschemes/Folder.xcscheme", in: directory)
            try write("// !$*UTF8*$!\n{ objects = { 1 = { isa = PBXFileReference; lastKnownFileType = folder; path = Core; }; }; }\n", "Folder.xcodeproj/project.pbxproj", in: directory)
            #expect(ProjectSetup.schemesInFiles(kind: "project", path: "Folder.xcodeproj", directory: directory) == nil)

            func workspace(_ refs: String) throws -> [String]? {
                try write("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Workspace version = \"1.0\">\n\(refs)</Workspace>\n", "App.xcworkspace/contents.xcworkspacedata", in: directory)
                return ProjectSetup.schemesInFiles(kind: "workspace", path: "App.xcworkspace", directory: directory)
            }
            #expect(try workspace("<FileRef location = \"group:App.xcodeproj\"></FileRef>\n") == ["App"])
            // The workspace's own schemes count too
            try write("<Scheme/>", "App.xcworkspace/xcshareddata/xcschemes/All.xcscheme", in: directory)
            #expect(try workspace("<FileRef location = \"group:App.xcodeproj\"></FileRef>\n") == ["All", "App"])
            #expect(try workspace("<FileRef location = \"group:App.xcodeproj\"></FileRef>\n<FileRef location = \"group:Bare.xcodeproj\"></FileRef>\n") == nil)
            #expect(try workspace("<FileRef location = \"group:App.xcodeproj\"></FileRef>\n<FileRef location = \"group:Packages/Core\"></FileRef>\n") == nil)
            #expect(try workspace("<Group location = \"container:Modules\"><FileRef location = \"group:Core.xcodeproj\"></FileRef></Group>\n<FileRef location = \"group:App.xcodeproj\"></FileRef>\n") == nil)
        }
    }

    /// The fields of the JSON that a program may rely on (planVersion 1).
    @Test(.enabled(if: available)) func theJSONHasTheFieldsOfItsVersion() throws {
        try withRepository { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            let plan = try xcmutate(["plan", "--json", "--since", "HEAD", "--package", ".", "--runner", "swiftpm"], in: directory).plan()
            for field in ["planVersion", "tool", "status", "summary", "workingDirectory", "root", "project", "base", "files", "mutants",
                          "settings", "recommendations", "deferred", "questions", "warnings", "run"] {
                #expect(plan[field] != nil, "\(field)")
            }
            #expect(Set(((plan["project"] as? [String: Any]) ?? [:]).keys) == ["kind", "path", "runner", "runnerSource"])
            #expect(Set(((plan["mutants"] as? [String: Any]) ?? [:]).keys).isSuperset(of: ["candidates", "selected", "ignored", "accepted", "selectedKeys", "countedBefore"]))
            #expect(Set(((plan["run"] as? [String: Any]) ?? [:]).keys) == ["arguments", "commandLine"])
        }
    }
}
