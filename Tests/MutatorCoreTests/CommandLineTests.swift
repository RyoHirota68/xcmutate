import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The built executable, run on small directories (no xcodebuild, no simulator): what `--since` selects under
/// git settings that change the output of git, and the exit
/// statuses of runs that end before the build.
@Suite(.serialized) struct CommandLineTests {
    /// The executable that the same build produced, next to the test bundle.
    static let executable: String? = {
        let candidates = Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent().appendingPathComponent("xcmutate").path }
            + [repositoryRoot.appendingPathComponent(".build/debug/xcmutate").path]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    static var available: Bool { executable != nil && FileManager.default.isExecutableFile(atPath: "/usr/bin/git") }

    private func run(_ arguments: [String], in directory: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try #require(Self.executable))
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// `show` and `apply` name one mutant by its key: their usage has no files and no --since, which `list` has.
    @Test(.enabled(if: Self.available)) func showAndApplyTakeNoFiles() throws {
        try withTemporaryDirectory("xcmutate-cli") { directory in
            for command in ["show", "apply"] {
                let help = try run([command, "--help"], in: directory)
                #expect(help.status == 0)
                #expect(!help.output.contains("<files>"), "\(command) --help")
                #expect(!help.output.contains("--since"), "\(command) --help")
            }
            #expect(try run(["list", "--help"], in: directory).output.contains("[<files> ...]"))
            let extra = try run(["apply", "Sources/A.swift::f()::boundary::0", "Sources/A.swift"], in: directory)
            #expect(extra.status == 64)
            #expect(extra.output.contains("Unexpected argument 'Sources/A.swift'"))
        }
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let result = try #require(runProcess("/usr/bin/git", ["-C", directory.path, "-c", "user.email=test@example.com", "-c", "user.name=Test",
                                                               "-c", "commit.gpgsign=false"] + arguments))
        try #require(result.status == 0, "git \(arguments.joined(separator: " ")): \(result.output)")
        return result.output
    }

    /// A repository with three committed Swift files; the caller changes them.
    private func withRepository(_ body: (URL) throws -> Void) throws {
        try withTemporaryDirectory("xcmutate-cli") { directory in
            try git(["init", "-q", "."], in: directory)
            for path in ["Sources/A.swift", "Sources/画面/B.swift", "Sources/C.swift"] {
                let url = directory.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "func keep(_ a: Int) -> Bool {\n    return a == 0\n}\n".write(to: url, atomically: true, encoding: .utf8)
            }
            try git(["add", "-A"], in: directory)
            try git(["commit", "-q", "-m", "init"], in: directory)
            try body(directory)
        }
    }

    private func change(_ path: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(path)
        let text = try String(contentsOf: url, encoding: .utf8)
        try (text + "func added(_ a: Int) -> Bool {\n    return a > 1\n}\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// The files that `list --since HEAD` finds mutants in.
    private func mutatedFiles(_ directory: URL, files: [String]) throws -> Set<String> {
        let result = try run(["list", "--since", "HEAD", "--root", "."] + files, in: directory)
        try #require(result.status == 0, "\(result.output)")
        return Set(result.output.split(separator: "\n").compactMap { line -> String? in
            guard line.contains(": ["), let colon = line.range(of: ".swift:") else { return nil }
            return String(line[..<colon.lowerBound]) + ".swift"
        })
    }

    static let all = ["Sources/A.swift", "Sources/画面/B.swift", "Sources/C.swift"]

    @Test(.enabled(if: available)) func sinceFindsChangesInPathsThatGitQuotes() throws {
        try withRepository { directory in
            try change("Sources/A.swift", in: directory)
            try change("Sources/画面/B.swift", in: directory)
            // An untracked file in a directory with a non-ASCII name
            try "func fresh(_ a: Int) -> Bool {\n    return a > 1\n}\n".write(to: directory.appendingPathComponent("Sources/画面/新規.swift"), atomically: true, encoding: .utf8)
            let files = Self.all + ["Sources/画面/新規.swift"]
            #expect(try mutatedFiles(directory, files: files) == ["Sources/A.swift", "Sources/画面/B.swift", "Sources/画面/新規.swift"])
            // The same with the setting that prints such paths as they are
            try git(["config", "core.quotePath", "false"], in: directory)
            #expect(try mutatedFiles(directory, files: files) == ["Sources/A.swift", "Sources/画面/B.swift", "Sources/画面/新規.swift"])
        }
    }

    @Test(.enabled(if: available)) func sinceDoesNotDependOnThePrefixSettingsOfGit() throws {
        try withRepository { directory in
            try change("Sources/A.swift", in: directory)
            for setting in ["diff.mnemonicPrefix", "diff.noprefix"] {
                try git(["config", setting, "true"], in: directory)
                #expect(try mutatedFiles(directory, files: Self.all) == ["Sources/A.swift"], "\(setting)")
                try git(["config", "--unset", setting], in: directory)
            }
        }
    }

    @Test(.enabled(if: available)) func sinceSeesChangesThatGitDiffHides() throws {
        try withRepository { directory in
            // assume-unchanged: `git diff` shows nothing for the file, the work copy has the changed text
            try change("Sources/A.swift", in: directory)
            try git(["update-index", "--assume-unchanged", "Sources/A.swift"], in: directory)
            #expect(try git(["diff", "HEAD", "--stat"], in: directory).isEmpty)
            #expect(try mutatedFiles(directory, files: Self.all) == ["Sources/A.swift"])
            try git(["update-index", "--no-assume-unchanged", "Sources/A.swift"], in: directory)
            // `*.swift -diff` in .gitattributes: git reports "Binary files differ" without lines
            try "*.swift -diff\n".write(to: directory.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
            try change("Sources/C.swift", in: directory)
            #expect(try mutatedFiles(directory, files: Self.all) == ["Sources/A.swift", "Sources/C.swift"])
        }
    }

    /// Only the added lines are mutated (the diff is read, not just the file names).
    @Test(.enabled(if: available)) func sinceMutatesOnlyTheChangedLines() throws {
        try withRepository { directory in
            try change("Sources/A.swift", in: directory)
            let result = try run(["list", "--since", "HEAD", "--root", ".", "Sources/A.swift"], in: directory)
            let lines = result.output.split(separator: "\n").filter { $0.contains(": [") }
            #expect(!lines.isEmpty)
            #expect(lines.allSatisfy { $0.hasPrefix("Sources/A.swift:5:") }, "\(result.output)")
        }
    }

    /// `diff.interHunkContext` joins nearby hunks of `git diff --unified=0` into one that holds the unchanged lines
    /// between them (#374). The lines and keys that `--since` selects are the same with the setting at 0, at 3 and
    /// left out: the unchanged comparison between two edits is not selected, the lines around a deletion are.
    @Test(.enabled(if: available)) func sinceSelectsTheSameLinesWhateverTheInterHunkContext() throws {
        try withRepository { directory in
            let url = directory.appendingPathComponent("Sources/A.swift")
            let before = (1...5).map { "    let v\($0) = a > \($0)\n" }.joined()
            try ("func f(_ a: Int) -> Bool {\n" + before + "    return v1 && v2 && v3 && v4 && v5\n}\n").write(to: url, atomically: true, encoding: .utf8)
            try git(["commit", "-q", "-am", "five comparisons"], in: directory)
            // Lines 2 and 4 change, line 3 does not; old line 6 (`v5`) is deleted, so new lines 5 and 6 are its neighbours
            let after = "    let v1 = a < 1\n    let v2 = a > 2\n    let v3 = a < 3\n    let v4 = a > 4\n"
            try ("func f(_ a: Int) -> Bool {\n" + after + "    return v1 && v2 && v3 && v4 && v5\n}\n").write(to: url, atomically: true, encoding: .utf8)
            func selection() throws -> [Substring] {
                let result = try run(["list", "--keys", "--since", "HEAD", "--root", ".", "Sources/A.swift"], in: directory)
                try #require(result.status == 0, "\(result.output)")
                return result.output.split(separator: "\n").filter { $0.contains(": [") }
            }
            let control = try selection()
            let lines = Set(control.compactMap { Int($0.split(separator: ":")[1]) })
            #expect(lines == [2, 4, 5, 6], "\(control)")
            for setting in ["0", "3"] {
                try git(["config", "diff.interHunkContext", setting], in: directory)
                #expect(try selection() == control, "diff.interHunkContext=\(setting)")
            }
            // What git itself prints with the setting at 3: one hunk over lines 2 to 5, without the deletion's neighbour
            #expect(try git(["diff", "--unified=0", "HEAD"], in: directory).contains("@@ -2,5 +2,4 @@"))
        }
    }

    /// Names that git quotes or ends with a tab in its `+++` header (#374): an escaped tab inside a quoted name, a
    /// tab and a space, spaces (a tab after the name), a double quote and non-ASCII letters. Each changed file is
    /// found under its own path, with git's default quoting and with `core.quotePath` off, tracked or untracked.
    @Test(.enabled(if: available)) func sinceFindsChangedFilesWhoseNamesGitQuotesOrEndsWithATab() throws {
        try withRepository { directory in
            let names = ["Sources/tab\tname.swift", "Sources/tab\t space.swift", "Sources/two spaces.swift", "Sources/quote\"d.swift", "Sources/画面/名前.swift"]
            let unchanged = ["Sources/tab\tkept.swift", "Sources/kept space.swift"]
            for path in names + unchanged {
                let url = directory.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "func keep(_ a: Int) -> Bool {\n    return a == 0\n}\n".write(to: url, atomically: true, encoding: .utf8)
            }
            try git(["add", "-A"], in: directory)
            try git(["commit", "-q", "-m", "quoted names"], in: directory)
            for path in names { try change(path, in: directory) }
            let untracked = "Sources/new\ttab.swift"
            try "func fresh(_ a: Int) -> Bool {\n    return a > 1\n}\n".write(to: directory.appendingPathComponent(untracked), atomically: true, encoding: .utf8)
            let files = Self.all + names + unchanged + [untracked]
            for quotePath in ["true", "false"] {
                try git(["config", "core.quotePath", quotePath], in: directory)
                #expect(try mutatedFiles(directory, files: files) == Set(names + [untracked]), "core.quotePath=\(quotePath)")
            }
            // Only the added lines, as for any other name
            let result = try run(["list", "--since", "HEAD", "--root", ".", "Sources/tab\t space.swift"], in: directory)
            let lines = result.output.split(separator: "\n").filter { $0.contains(": [") }
            #expect(!lines.isEmpty && lines.allSatisfy { $0.hasPrefix("Sources/tab\t space.swift:5:") }, "\(result.output)")
        }
    }

    private func runArguments(_ directory: URL, _ extra: [String]) -> [String] {
        ["run", "--root", ".", "--package", ".", "--scheme", "None", "--destination", "platform=macOS", "--no-caffeinate",
         "--work-dir", directory.appendingPathComponent(".build/work").path, "--reporter", "text"] + extra
    }

    /// A key that names nothing is not "0 mutants, success".
    @Test(.enabled(if: available)) func onlyWithKeysThatNameNothingIsAnError() throws {
        try withRepository { directory in
            let result = try run(runArguments(directory, ["--only", "Sources/A.swift::keep(_:)::equality-flip::0000000000000000", "--fail-on-survived"]), in: directory)
            #expect(result.status == 2, "\(result.output)")
            #expect(result.output.contains("none of the 1 keys given with --only names a mutant"))
        }
    }

    /// The file of a key of --only is checked as those of --retry-unresolved are (#337): a path outside the root or
    /// with control characters is a usage error before anything is read, a file reached through a symbolic link is
    /// not mutated, one file is not instrumented twice, and a key of a file inside the root selects its mutant as before.
    @Test(.enabled(if: available)) func onlyTakesKeysOfFilesInsideTheRootOnly() throws {
        try withRepository { directory in
            let outside = directory.deletingLastPathComponent().appendingPathComponent(directory.lastPathComponent + "-outside.swift")
            let text = "func keep(_ a: Int) -> Bool {\n    return a == 0\n}\n"
            try text.write(to: outside, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: outside) }
            let listed = try run(["list", "--keys", "--root", ".", "Sources/A.swift"], in: directory)
            let key = try #require(listed.output.split(separator: "\n").first.flatMap { $0.split(separator: " ").last }.map(String.init))
            let tail = String(key.dropFirst("Sources/A.swift".count))
            for file in ["../" + outside.lastPathComponent, "Sources/../../" + outside.lastPathComponent, outside.path, "Sources/A\n.swift"] {
                let result = try run(runArguments(directory, ["--only", file + tail]), in: directory)
                #expect(result.status == 64, "\(file.debugDescription): \(result.output)")
                #expect(result.output.contains("the key names the file"), "\(result.output)")
                #expect(!result.output.contains("work copy"), "\(result.output)")
            }
            // A link to the file outside that the project does not hold (git ignores it): not mutated (and not by the
            // default selection either), the file is untouched
            try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("Sources/L.swift").path, withDestinationPath: outside.path)
            try "Sources/L.swift\n".write(to: directory.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            let linked = try run(runArguments(directory, ["--only", "Sources/L.swift" + tail]), in: directory)
            #expect(linked.status == 2, "\(linked.output)")
            #expect(linked.output.contains("--only: Sources/L.swift is not mutated (it is a symbolic link to a file outside the root that the project does not hold); its keys name no mutant in this run"), "\(linked.output)")
            #expect(linked.output.contains("none of the 1 keys given with --only names a mutant"), "\(linked.output)")
            #expect(try String(contentsOf: outside, encoding: .utf8) == text)
            // Two spellings of one file: one file, the key in the form of a report selects its mutant
            let spelled = try run(runArguments(directory, ["--only", "./Sources/A.swift" + tail, "--only", key]), in: directory)
            #expect(spelled.output.contains("--only: 2 keys given (1 different ones), 1 mutants selected"), "\(spelled.output)")
            #expect(spelled.output.contains("1 mutant in 1 file"), "\(spelled.output)")
            #expect(!spelled.output.contains("no mutant with key"), "\(spelled.output)")
            let dotted = try run(runArguments(directory, ["--only", "./Sources//A.swift" + tail]), in: directory)
            #expect(dotted.output.contains("--only: 1 keys given, 1 mutants selected"), "\(dotted.output)")
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("sources/a.swift").path) {
                let cased = try run(runArguments(directory, ["--only", "sources/a.swift" + tail, "--only", key]), in: directory)
                #expect(cased.status == 64, "\(cased.output)")
                #expect(cased.output.contains("--only: the keys name one file as Sources/A.swift and sources/a.swift"), "\(cased.output)")
            }
            let plain = try run(runArguments(directory, ["--only", key]), in: directory)
            #expect(plain.output.contains("--only: 1 keys given, 1 mutants selected"), "\(plain.output)")
            // show and apply take the same keys (#338): the file outside, directly or through the link, is neither
            // read nor written
            for command in ["show", "apply"] {
                for file in ["../" + outside.lastPathComponent, outside.path] {
                    let result = try run([command, "--root", ".", file + tail], in: directory)
                    #expect(result.status == 64, "\(command) \(file): \(result.output)")
                    #expect(result.output.contains("\(command) \(file + tail): the key names the file \(file), which is not a path inside the root"), "\(result.output)")
                }
                let linkedKey = try run([command, "--root", ".", "Sources/L.swift" + tail], in: directory)
                #expect(linkedKey.status == 64, "\(command): \(linkedKey.output)")
                #expect(linkedKey.output.contains("\(command): the key names the file Sources/L.swift, which is not read: it is a symbolic link to a file outside the root that the project does not hold"), "\(linkedKey.output)")
            }
            #expect(try String(contentsOf: outside, encoding: .utf8) == text)
            let shown = try run(["show", "--root", ".", key], in: directory)
            #expect(shown.status == 0 && shown.output.contains("+++ "), "\(shown.output)")
            // A file that links to a file under the root: its keys work as those of the run of all files
            try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("Sources/LA.swift").path, withDestinationPath: "A.swift")
            let inside = "Sources/LA.swift" + tail
            #expect(try run(["show", "--root", ".", inside], in: directory).status == 0)
            let insideRun = try run(runArguments(directory, ["--only", inside]), in: directory)
            #expect(insideRun.output.contains("--only: 1 keys given, 1 mutants selected"), "\(insideRun.output)")
            // A link to the file outside that git tracks: the run of all files mutates it and reports its keys, which
            // --only and show take; the file it points to is read, never written
            try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("Sources/Shared.swift").path, withDestinationPath: outside.path)
            try git(["add", "Sources/Shared.swift"], in: directory)
            try git(["commit", "-q", "-m", "shared"], in: directory)
            let sharedKey = "Sources/Shared.swift" + tail
            #expect(try run(["list", "--keys", "--root", ".", "Sources/Shared.swift"], in: directory).output.contains(sharedKey))
            let shared = try run(runArguments(directory, ["--only", sharedKey]), in: directory)
            #expect(shared.output.contains("--only: 1 keys given, 1 mutants selected"), "\(shared.output)")
            #expect(try run(["show", "--root", ".", sharedKey], in: directory).status == 0)
            #expect(try String(contentsOf: outside, encoding: .utf8) == text)
            // ... also beside the keys of the file it points to: two files, as in the run of all files
            let pair = try run(runArguments(directory, ["--only", inside, "--only", key]), in: directory)
            #expect(pair.output.contains("--only: 2 keys given, 2 mutants selected"), "\(pair.output)")
            // The rest of a key may hold a line break: a message shows the key on one line
            let broken = "Sources/A.swift::x\n::error file=README.md::forged\n::boundary::0"
            let none = try run(runArguments(directory, ["--only", broken]), in: directory)
            #expect(none.status == 2 && none.output.contains("(first: Sources/A.swift::x ::error file=README.md::forged ::boundary::0)"), "\(none.output)")
            for command in ["show", "apply"] {
                let result = try run([command, "--root", ".", broken], in: directory)
                #expect(result.status == 64 && result.output.contains("has the key Sources/A.swift::x ::error file=README.md::forged ::boundary::0."), "\(result.output)")
                #expect(!result.output.contains("\n::error"), "\(result.output)")
            }
        }
    }

    /// A file that the tool's parser rejects although the compiler accepts it: named, and no gate passes.
    @Test(.enabled(if: available)) func aFileThatCannotBeParsedIsNamedAndFailsTheGate() throws {
        try withRepository { directory in
            let source = "public func gate(_ x: Int) -> Bool {\n    return x > 10\n}\n#if compiler(>=99.0)\npublic func future() { this is syntax from a future compiler @@ }\n#endif\n"
            try source.write(to: directory.appendingPathComponent("Sources/Future.swift"), atomically: true, encoding: .utf8)
            let gated = try run(runArguments(directory, ["--fail-on-survived", "--fail-under", "100", "Sources/Future.swift"]), in: directory)
            #expect(gated.status == 7, "\(gated.output)")
            #expect(gated.output.contains("Sources/Future.swift was not mutated"))
            #expect(gated.output.contains("[skippedFile]"))
            #expect(gated.output.contains("the gate cannot be confirmed"))
            // Without a gate the run ends normally, and still says so
            let plain = try run(runArguments(directory, ["Sources/Future.swift"]), in: directory)
            #expect(plain.status == 0)
            #expect(plain.output.contains("Sources/Future.swift was not mutated"))
        }
    }

    /// A work directory that the tool did not make, through the command line.
    @Test(.enabled(if: available)) func anExistingDirectoryIsNotUsedAsWorkDirectory() throws {
        try withRepository { directory in
            let other = directory.appendingPathComponent(".build/documents")
            try FileManager.default.createDirectory(at: other.appendingPathComponent("src"), withIntermediateDirectories: true)
            try "keep me".write(to: other.appendingPathComponent("src/notes.txt"), atomically: true, encoding: .utf8)
            var arguments = runArguments(directory, ["Sources/A.swift"])
            arguments[arguments.firstIndex(of: "--work-dir")! + 1] = other.path
            let result = try run(arguments, in: directory)
            #expect(result.status == 2, "\(result.output)")
            #expect(result.output.contains("was not made by xcmutate"))
            #expect(try String(contentsOf: other.appendingPathComponent("src/notes.txt"), encoding: .utf8) == "keep me")
        }
    }

    /// A path that does not exist is said not to exist (and not to be "outside the root"), also under a symbolic link.
    @Test(.enabled(if: available)) func aPathThatDoesNotExistIsNamedAsSuch() throws {
        try withRepository { directory in
            let missing = try run(runArguments(directory, ["Sources/NoSuchFile.swift"]), in: directory)
            #expect(missing.status == 64, "\(missing.output)")
            #expect(missing.output.contains("Sources/NoSuchFile.swift does not exist"))
            // The same directory reached through a symbolic link: an existing file is still inside the root
            let link = directory.deletingLastPathComponent().appendingPathComponent("link-\(UUID().uuidString)")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
            defer { try? FileManager.default.removeItem(at: link) }
            let listed = try run(["list", "--root", ".", "Sources/A.swift"], in: link)
            #expect(listed.status == 0, "\(listed.output)")
            let viaLink = try run(runArguments(link, ["--only", "Sources/A.swift::nothing::boundary::0", "Sources/A.swift"]), in: link)
            #expect(viaLink.output.contains("none of the 1 keys"), "\(viaLink.output)")
            // A project that only --prepare creates need not exist yet
            var arguments = runArguments(directory, ["--only", "Sources/A.swift::nothing::boundary::0"])
            arguments.replaceSubrange(arguments.firstIndex(of: "--package")!...arguments.firstIndex(of: "--package")! + 1, with: ["--project", "Generated.xcodeproj"])
            let generated = try run(arguments, in: directory)
            #expect(generated.output.contains("none of the 1 keys"), "\(generated.output)")
        }
    }

    @Test(.enabled(if: available)) func mistakesInOptionsAreUsageErrors() throws {
        try withRepository { directory in
            let operatorName = try run(runArguments(directory, ["--disable-operator", "boundry", "Sources/A.swift"]), in: directory)
            #expect(operatorName.status == 64, "\(operatorName.output)")
            #expect(operatorName.output.contains("unknown operator boundry"))
            let noScheme = try run(["run", "--root", ".", "--project", "App.xcodeproj", "--destination", "platform=macOS"], in: directory)
            #expect(noScheme.status == 64)
            #expect(noScheme.output.contains("need --scheme"))
            // The recheck of survivors belongs to --select-tests reach: both spellings are refused without it
            for flag in ["--recheck-survivors", "--no-recheck-survivors"] {
                let result = try run(runArguments(directory, [flag, "Sources/A.swift"]), in: directory)
                #expect(result.status == 64, "\(result.output)")
                #expect(result.output.contains("\(flag) needs --select-tests reach"))
            }
            // The second run at the start of a shared process is narrowed only with both options
            let wideGate = try run(runArguments(directory, ["--shared-process", "--no-narrow-gate", "Sources/A.swift"]), in: directory)
            #expect(wideGate.status == 64, "\(wideGate.output)")
            #expect(wideGate.output.contains("--no-narrow-gate needs shared processes (not --shared-process off) and --select-tests reach"))
            // Shared processes start the test host themselves: --launch-directly is for runs without them
            for given in [["--shared-process"], ["--shared-process", "auto"], ["--shared-process=auto"]] {
                let both = try run(runArguments(directory, given + ["--launch-directly", "Sources/A.swift"]), in: directory)
                #expect(both.status == 64, "\(both.output)")
                #expect(both.output.contains("--launch-directly is for runs without shared processes"))
            }
            // Shared processes are the default (auto): the options that change them need no --shared-process, but they
            // are refused with --shared-process off, and with --launch-directly, which leaves shared processes out
            for (given, why) in [(["--shared-process", "off"], "shared processes (not --shared-process off)"), (["--shared-process=off"], "shared processes (not --shared-process off)"),
                                 (["--launch-directly"], "shared processes, which --launch-directly leaves out")] {
                let result = try run(runArguments(directory, given + ["--trust-shared-survivors", "Sources/A.swift"]), in: directory)
                #expect(result.status == 64, "\(result.output)")
                #expect(result.output.contains("--trust-shared-survivors needs \(why)"), "\(result.output)")
            }
            let offAndOn = try run(runArguments(directory, ["--shared-process", "off", "--shared-process", "Sources/A.swift"]), in: directory)
            #expect(offAndOn.status == 64 && offAndOn.output.contains("Give one of --shared-process, --shared-process auto and --shared-process off"), "\(offAndOn.output)")
        }
    }

    /// Two options at one file end the run with exit code 64 before anything is opened, built or run (#477): the
    /// files keep their bytes, also when the config file's profile gives one of the paths and the command line the
    /// other, and when the file is the accepted file at its default path, which only the run knows.
    @Test(.enabled(if: available)) func filesThatTwoOptionsNameAreLeftAsTheyWere() throws {
        try withRepository { directory in
            let baseline = directory.appendingPathComponent("baseline.json")
            let history = directory.appendingPathComponent("history.jsonl")
            let accepted = directory.appendingPathComponent("xcmutate.accepted.json")
            let files = [baseline: #"{"version": 1, "results": []}"# + "\n", history: #"{"commit": "abc"}"# + "\n",
                         accepted: #"{"accepted": []}"# + "\n"]
            for (url, text) in files { try text.write(to: url, atomically: true, encoding: .utf8) }
            try "profiles:\n  ci:\n    baselineReport: baseline.json\n".write(to: directory.appendingPathComponent("xcmutate.yml"), atomically: true, encoding: .utf8)
            func unchanged() throws -> Bool { try files.allSatisfy { url, text in try String(contentsOf: url, encoding: .utf8) == text } }
            let workDirectory = directory.appendingPathComponent(".build/work")
            for (given, message) in [
                (["--baseline-report", "./baseline.json", "--progress-file", baseline.path], "--progress-file and --baseline-report name the same file"),
                (["--profile", "ci", "--progress-file", "baseline.json"], "--progress-file and --baseline-report (from profile ci) name the same file"),
                (["--history", "history.jsonl", "--report", "markdown:\(history.path)"], "--history and --report markdown name the same file"),
                (["--progress-file", "xcmutate.accepted.json"], "--progress-file and the accepted file (from default) name the same file"),
            ] {
                let result = try run(runArguments(directory, given + ["Sources/A.swift"]), in: directory)
                #expect(result.status == 64, "\(given): \(result.output)")
                #expect(result.output.contains(message), "\(given): \(result.output)")
                #expect(try unchanged(), "\(given)")
                // Nothing was started: the work directory was not made
                #expect(!FileManager.default.fileExists(atPath: workDirectory.path), "\(given)")
            }
            // A conflict that only the run finds and that is not the progress file's: the progress file ends with it
            let progress = directory.appendingPathComponent("progress.jsonl")
            let result = try run(runArguments(directory, ["--progress-file", progress.path, "--history", "xcmutate.accepted.json", "Sources/A.swift"]), in: directory)
            #expect(result.status == 64, "\(result.output)")
            #expect(result.output.contains("--history and the accepted file (from default) name the same file"), "\(result.output)")
            #expect(try unchanged())
            let last = try #require(String(contentsOf: progress, encoding: .utf8).split(separator: "\n").last)
            let end = try #require(JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
            #expect(end["event"] as? String == "runEnd" && end["exitCode"] as? Int == 64, "\(end)")
        }
    }

    /// An earlier report with keys of another scheme is refused instead of failing the gate for every mutant.
    @Test(.enabled(if: available)) func aBaselineReportOfAnotherKeySchemeIsRefused() throws {
        try withRepository { directory in
            let old = directory.appendingPathComponent("old.json")
            try #"{"version": 1, "keyVersion": 1, "tool": {"name": "xcmutate", "version": "0.0.1"}, "results": []}"#.write(to: old, atomically: true, encoding: .utf8)
            let result = try run(runArguments(directory, ["--baseline-report", old.path, "Sources/A.swift"]), in: directory)
            #expect(result.status == 64, "\(result.output)")
            #expect(result.output.contains("stable keys of scheme 1"))
        }
    }
}

extension CommandLineTests {
    /// Every command that matches keys from a JSON report refuses one whose `keyVersion` is missing, not an integer or
    /// of another scheme (#644), with exit status 64 and a message that names the report, what is wrong and what to do,
    /// before it writes anything: `merge` writes no report in either order of a valid and an invalid shard, and
    /// `accept --report` leaves the accepted file as it was, byte for byte.
    @Test(.enabled(if: Self.available)) func commandsThatMatchKeysRefuseAReportWithoutTheirKeyScheme() throws {
        try withRepository { directory in
            func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) }
            let current = "\(MutantKeyScheme.version)"
            try ReportKeySchemeTests.report(keyVersion: current, shard: (1, 2)).write(to: directory.appendingPathComponent("first.json"))
            try ReportKeySchemeTests.report(keyVersion: current, shard: (2, 2)).write(to: directory.appendingPathComponent("second.json"))
            // The valid reports pass every command
            let merged = try run(["merge", "first.json", "second.json", "--report", "json:out.json"], in: directory)
            #expect(merged.status == 0, "\(merged.output)")
            #expect(exists("out.json"))
            try FileManager.default.removeItem(at: directory.appendingPathComponent("out.json"))
            let compared = try run(["compare", "first.json", "first.json"], in: directory)
            #expect(compared.status == 0, "\(compared.output)")
            let key = ShardTests.keys.first { ShardAssignment.share(of: $0, count: 2) == 1 }!
            let accepted = try run(["accept", key, "--reason", "equivalent", "--file", "accepted.json", "--report", "second.json"], in: directory)
            #expect(accepted.status == 0, "\(accepted.output)")
            let acceptedFile = try Data(contentsOf: directory.appendingPathComponent("accepted.json"))
            #expect(String(decoding: acceptedFile, as: UTF8.self).contains("App/Cart.swift:"), "the location from the report")

            for (name, json, outcome) in ReportKeySchemeTests.table where outcome != .accepted {
                try ReportKeySchemeTests.report(keyVersion: json, shard: (2, 2)).write(to: directory.appendingPathComponent("bad.json"))
                let advice = outcome == .missing ? "keyVersion" : "scheme \(json ?? "")"
                var results: [(String, (status: Int32, output: String))] = []
                for inputs in [["bad.json"], ["first.json", "bad.json"], ["bad.json", "first.json"]] {
                    let result = try run(["merge"] + inputs + ["--report", "json:out.json", "--reporter", "markdown"], in: directory)
                    results.append(("merge \(inputs)", result))
                    #expect(result.output.contains(outcome == .missing ? "Merge the JSON reports that run --shard wrote, unchanged" : "Merge the reports with the version"),
                            "\(name): \(result.output)")
                    #expect(!exists("out.json") && !exists("report"), "\(name), \(inputs): a report was written")
                }
                for inputs in [["first.json", "bad.json"], ["bad.json", "first.json"]] {
                    let result = try run(["compare"] + inputs, in: directory)
                    results.append(("compare \(inputs)", result))
                    #expect(result.output.contains("Run both again with this version"), "\(name): \(result.output)")
                }
                let accept = try run(["accept", key, "--reason", "other", "--file", "accepted.json", "--report", "bad.json"], in: directory)
                results.append(("accept --report", accept))
                #expect(accept.output.contains("Run again and accept from the new report"), "\(name): \(accept.output)")
                #expect(try Data(contentsOf: directory.appendingPathComponent("accepted.json")) == acceptedFile, "\(name): the accepted file changed")
                results.append(("run --baseline-report", try run(runArguments(directory, ["--baseline-report", "bad.json", "Sources/A.swift"]), in: directory)))
                results.append(("run --retry-unresolved", try run(runArguments(directory, ["--retry-unresolved", "bad.json"]), in: directory)))
                for (command, result) in results {
                    #expect(result.status == 64, "\(name), \(command): \(result.output)")
                    #expect(result.output.contains("bad.json"), "\(name), \(command): \(result.output)")
                    #expect(result.output.contains(advice), "\(name), \(command): \(result.output)")
                }
            }
        }
    }
}

// MARK: The guide for coding agents

extension CommandLineTests {
    private static var guideURL: URL { repositoryRoot.appendingPathComponent("docs/agent-guide.md") }

    /// `agent-guide` prints docs/agent-guide.md byte for byte, from a string compiled into the executable
    /// (scripts/generate-agent-guide.py makes it): nothing on standard error, exit status 0, in any directory.
    @Test func theGuideForAgentsIsTheDocumentByteForByte() throws {
        let document = try Data(contentsOf: Self.guideURL)
        #expect(Data(AgentGuide.text.utf8) == document, "run scripts/generate-agent-guide.py")
        guard let executable = Self.executable else { return }
        try withTemporaryDirectory { directory in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["agent-guide"]
            process.currentDirectoryURL = directory
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            let printed = output.fileHandleForReading.readDataToEndOfFile()
            let complaints = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            #expect(printed == document)
            #expect(complaints.isEmpty)
        }
    }

    /// `list --since <ref>` without file arguments takes the changed files among those that `run` would mutate,
    /// uncommitted changes included (the guide counts the mutants of a change this way).
    @Test(.enabled(if: available)) func listWithSinceNeedsNoFileArguments() throws {
        try withRepository { directory in
            try change("Sources/A.swift", in: directory)
            let result = try run(["list", "--since", "HEAD"], in: directory)
            #expect(result.status == 0, "\(result.output)")
            #expect(result.output.contains("Sources/A.swift:"))
            #expect(!result.output.contains("Sources/C.swift:"))
            #expect(result.output.hasSuffix(" ignored, 1 files\n"))
            // Without --since there is nothing to choose the files by
            let bare = try run(["list"], in: directory)
            #expect(bare.status == 64)
            #expect(bare.output.contains("give --since <ref>"))
            #expect(try run(["instrument", "--in-place"], in: directory).status == 64)
        }
    }

    /// A profile with `since: null` (what init writes without a default branch) asks for the base: `run` stops with
    /// usage error 64 before it writes a progress file or a work directory, and `plan` asks one question and offers no
    /// command, from a process that knows nothing of the setup. A base, files or `--only` answer it.
    @Test(.enabled(if: available)) func aProfileThatAsksForABaseStopsWithoutOne() throws {
        try withRepository { directory in
            try "run:\n  package: .\n  runner: swiftpm\nprofiles:\n  pr:\n    since: null\n".write(to: directory.appendingPathComponent("xcmutate.yml"), atomically: true, encoding: .utf8)
            let refused = try run(["run", "--profile", "pr", "--progress-file", "progress.json", "--work-dir", "work"], in: directory)
            #expect(refused.status == 64, "\(refused.output)")
            #expect(refused.output.contains("`since` of `profiles.pr` in xcmutate.yml is null"))
            #expect(refused.output.contains("run --profile pr --since origin/<branch>"))
            for left in ["progress.json", "work", ".build"] {
                #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(left).path), "\(left)")
            }
            let plan = try run(["plan", "--profile", "pr", "--format", "json"], in: directory)
            #expect(plan.status == 3, "\(plan.output)")
            let document = try #require(try JSONSerialization.jsonObject(with: Data(plan.output.utf8)) as? [String: Any])
            #expect(document["status"] as? String == "needsInput")
            let questions = try #require(document["questions"] as? [[String: Any]])
            #expect(questions.map { $0["kind"] as? String } == ["base"])
            #expect((questions.first?["question"] as? String)?.contains("plan --profile pr --since origin/<branch>") == true)
            #expect(document["run"] == nil || document["run"] is NSNull)
            // With a base, the plan goes on to the files (none changed since HEAD: nothing to run, not every file)
            let based = try run(["plan", "--profile", "pr", "--since", "HEAD", "--format", "json"], in: directory)
            let basedDocument = try #require(try JSONSerialization.jsonObject(with: Data(based.output.utf8)) as? [String: Any])
            #expect(basedDocument["status"] as? String == "noCandidates", "\(based.output)")
            #expect((basedDocument["mutants"] as? [String: Any])?["selected"] as? Int == 0)
            // Files or --only choose the mutants themselves: the run goes on to its other checks (here the
            // destination that a package with the xcodebuild runner needs)
            try "run:\n  package: .\nprofiles:\n  pr:\n    since: null\n".write(to: directory.appendingPathComponent("xcmutate.yml"), atomically: true, encoding: .utf8)
            for extra in [["Sources/A.swift"], ["--only", "Sources/A.swift::keep(_:)::boundary::0"]] {
                let other = try run(["run", "--profile", "pr"] + extra, in: directory)
                #expect(other.status == 64 && !other.output.contains("is null"), "\(extra): \(other.output)")
            }
        }
    }

    /// Every key of the config file's run options stands for an option that `run` has (`RunProfile.keys` is the one
    /// table that ties them together), and a file's value reaches the run unless the command line sets it.
    @Test(.enabled(if: available)) func everyRunOptionOfTheConfigFileIsAnOptionOfRun() throws {
        let help = try run(["run", "--help"], in: FileManager.default.temporaryDirectory).output
        for key in RunProfile.keys {
            #expect(help.contains(key.option + " ") || help.contains(key.option + ",") || help.contains(key.option + "\n") || key.kind == .sharedProcess && help.contains("--shared-process"), "\(key.name): \(key.option) is not an option of run")
            for alias in key.aliases {
                #expect(help.contains(alias + " ") || help.contains(alias + ",") || help.contains(alias + "\n"), "\(key.name): \(alias) is not an option of run")
            }
        }
        #expect(Set(RunProfile.keys.map(\.name)).count == RunProfile.keys.count)
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("config.json")
            try #"{"run": {"scheme": "App", "destination": ["id=A", "id=B"], "sharedProcess": "auto", "failUnder": 80, "failOnSurvived": false, "_why": {"scheme": "only one"}}, "profiles": {"pr": {"since": "origin/main", "selectTests": "reach", "scheme": "PR", "typo": 1}}}"#.write(to: file, atomically: true, encoding: .utf8)
            let common = try RunProfile.expand(configAt: file, profile: nil, given: ["run"])
            #expect(common.arguments == ["--destination", "id=A", "--destination", "id=B", "--fail-under", "80", "--scheme", "App", "--shared-process-auto"])
            #expect(common.sources["scheme"] == "config" && common.warnings.isEmpty)
            // The profile over `run`, the command line over both
            let profile = try RunProfile.expand(configAt: file, profile: "pr", given: ["run", "--since", "HEAD~1", "--destination=id=C"])
            #expect(profile.arguments == ["--fail-under", "80", "--scheme", "PR", "--select-tests", "reach", "--shared-process-auto"])
            #expect(profile.sources["scheme"] == "profile pr" && profile.overridden == ["destination", "since"])
            #expect(profile.warnings.count == 1 && profile.warnings[0].contains("unknown run option `typo`"))
            // false is `off`: without an option the run would decide as with "auto" (the default)
            let off = directory.appendingPathComponent("off.json")
            try #"{"run": {"scheme": "App", "sharedProcess": false}}"#.write(to: off, atomically: true, encoding: .utf8)
            #expect(try RunProfile.expand(configAt: off, profile: nil, given: ["run"]).arguments == ["--scheme", "App", "--shared-process-off"])
            for given in [["run", "--shared-process", "off"], ["run", "--shared-process=off"], ["run", "--shared-process"]] {
                let expanded = try RunProfile.expand(configAt: off, profile: nil, given: given)
                #expect(expanded.arguments == ["--scheme", "App"] && expanded.overridden == ["sharedProcess"], "\(given)")
            }
            #expect(throws: RunProfile.Failure.self) { try RunProfile.expand(configAt: file, profile: "nightly", given: ["run"]) }
            try #"{"run": {"workers": "two"}}"#.write(to: file, atomically: true, encoding: .utf8)
            #expect(throws: RunProfile.Failure.self) { try RunProfile.expand(configAt: file, profile: nil, given: ["run"]) }
        }
    }

    /// `"confirmKills": "none"` makes verdicts weaker, so the file cannot hold it (in `run` or in a profile, even when
    /// the command line sets the option), while `--confirm-kills none` on the command line is still taken.
    @Test func theConfigFileCannotTurnOffTheConfirmationOfKills() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("config.json")
            try #"{"run": {"confirmKills": "none"}}"#.write(to: file, atomically: true, encoding: .utf8)
            #expect { try RunProfile.expand(configAt: file, profile: nil, given: ["run"]) } throws: { error in
                (error as? RunProfile.Failure)?.description.contains("--confirm-kills none") == true
            }
            #expect(throws: RunProfile.Failure.self) { try RunProfile.expand(configAt: file, profile: nil, given: ["run", "--confirm-kills", "auto"]) }
            try #"{"run": {"confirmKills": "all"}, "profiles": {"fast": {"confirmKills": "none"}}}"#.write(to: file, atomically: true, encoding: .utf8)
            #expect(throws: RunProfile.Failure.self) { try RunProfile.expand(configAt: file, profile: "fast", given: ["run"]) }
            let common = try RunProfile.expand(configAt: file, profile: nil, given: ["run"])
            #expect(common.arguments == ["--confirm-kills", "all"])
            let typed = try RunProfile.expand(configAt: file, profile: nil, given: ["run", "--confirm-kills", "none"])
            #expect(typed.arguments.isEmpty && typed.overridden == ["confirmKills"])
        }
    }

    /// The config file at the root decides what `run` reads: two of them (the YAML file and the JSON file of an earlier
    /// version) stop it with exit code 64 and both paths, a wrong value stops it with a link to the keys, and the help
    /// is shown whatever the file holds.
    @Test(.enabled(if: available)) func runFindsOneConfigFileAndShowsItsHelpAnyway() throws {
        try withTemporaryDirectory { directory in
            _ = runProcess("/usr/bin/git", ["-C", directory.path, "init", "-q"])
            try "run:\n  failOnSurvived: yes\n".write(to: directory.appendingPathComponent("xcmutate.yml"), atomically: true, encoding: .utf8)
            let wrong = try run(["run", "--scheme", "X"], in: directory)
            #expect(wrong.status == 64 && wrong.output.contains("must be true or false") && wrong.output.contains(ConfigFile.runOptionsDocumentation))
            let help = try run(["run", "--help"], in: directory)
            #expect(help.status == 0 && help.output.contains("--profile"))
            try "{}".write(to: directory.appendingPathComponent("xcmutate.config.json"), atomically: true, encoding: .utf8)
            let both = try run(["run", "--scheme", "X"], in: directory)
            #expect(both.status == 64 && both.output.contains("more than one config file") && both.output.contains("xcmutate.config.json"))
        }
    }

    /// Every `--option` and every subcommand that the guide names exists (read from the help of the executable), so
    /// that an agent following it does not meet "Unknown option".
    @Test(.enabled(if: available)) func theGuideNamesOnlyOptionsAndSubcommandsThatExist() throws {
        let guide = try String(contentsOf: Self.guideURL, encoding: .utf8)
        let here = FileManager.default.temporaryDirectory
        func words(_ text: String, _ pattern: String) -> Set<String> {
            let regex = try! NSRegularExpression(pattern: pattern)
            let range = NSRange(text.startIndex..., in: text)
            return Set(regex.matches(in: text, range: range).compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } })
        }
        let top = try run(["--help"], in: here).output
        let subcommands = words(top, #"(?m)^  ([a-z][a-z-]+)  "#).subtracting(["help"])
        #expect(subcommands.isSuperset(of: ["run", "list", "accept", "clean", "instrument", "agent-guide"]))
        var options: Set<String> = []
        for subcommand in subcommands {
            options.formUnion(words(try run([subcommand, "--help"], in: here).output, #"(--[a-z][a-z-]*)"#))
        }
        let named = words(guide, #"(--[a-z][a-z-]*)"#)
        #expect(named.count > 20)
        let unknown = named.subtracting(options).sorted()
        #expect(unknown.isEmpty, "the guide names options that no subcommand has: \(unknown)")
        let used = words(guide, #"xcmutate ([a-z][a-z-]+)"#).subtracting(["makes", "is", "works", "learned"])
        let missing = used.filter { !subcommands.contains($0) }.sorted()
        #expect(missing.isEmpty, "the guide names subcommands that do not exist: \(missing)")
        #expect(used.isSuperset(of: ["run", "list", "accept", "clean", "agent-guide"]))
    }

    /// The warnings and the fields of the report for agents that the guide names are the ones the tool writes.
    @Test func theGuideNamesOnlyWarningsAndFieldsThatExist() throws {
        let guide = try String(contentsOf: Self.guideURL, encoding: .utf8)
        // The rows of the table of warnings: "| `kind`, `kind` | what it means |"
        let table = guide.components(separatedBy: "| Warning | What it means for you |").dropFirst().first?.components(separatedBy: "\n\n").first ?? ""
        var kinds: [String] = []
        for row in table.split(separator: "\n").dropFirst() {
            let cell = row.split(separator: "|", omittingEmptySubsequences: true).first.map(String.init) ?? ""
            kinds += cell.split(separator: "`").enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
        }
        #expect(kinds.count >= 13)
        var sources = ""
        let sourcesDirectory = repositoryRoot.appendingPathComponent("Sources")
        for case let file as URL in FileManager.default.enumerator(at: sourcesDirectory, includingPropertiesForKeys: nil)! where file.pathExtension == "swift" {
            sources += (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }
        for kind in kinds {
            #expect(sources.contains("kind: \"\(kind)\""), "no warning of kind \(kind) is written by the tool")
        }
        // The fields, in a report with one gap
        var report = ConfigJournalAndReportTests.report([(.survived, "App/Cart.swift"), (.runnerError, "App/Cart.swift")])
        report.warnings = [RunWarning(kind: "sampled", message: "m")]
        let data = try JSONEncoder().encode(AgentReport(report: report))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for field in ["warnings", "unevaluatedCount", "interrupted", "pendingCount", "scopes", "obligations", "score", "counts"] {
            #expect(json[field] != nil, "the report for agents has no field \(field)")
            #expect(guide.contains("`\(field)`") || guide.contains("`\(field)[") || guide.contains("`\(field)["), "the guide does not name \(field)")
        }
        let scope = try #require((json["scopes"] as? [[String: Any]])?.first)
        for field in ["file", "startLine", "endLine", "source", "gaps"] { #expect(scope[field] != nil, "a scope has no field \(field)") }
        let gap = try #require((scope["gaps"] as? [[String: Any]])?.first)
        for field in ["key", "gap", "line", "column", "mutator", "original", "replacement"] { #expect(gap[field] != nil, "a gap has no field \(field)") }
        #expect(["notReached", "notDetected"].contains(gap["gap"] as? String ?? ""))
    }
}

// MARK: agent-guide --install

extension CommandLineTests {
    /// The skill compiled into the tool is the file of this repository, byte for byte.
    @Test func theInstalledSkillIsTheFileOfTheRepository() throws {
        let file = try Data(contentsOf: repositoryRoot.appendingPathComponent(".claude/skills/mutation-test-loop/SKILL.md"))
        #expect(Data(AgentSkill.text.utf8) == file, "run scripts/generate-agent-guide.py")
        // What Codex requires of a SKILL.md, and what Claude Code recommends
        #expect(AgentSkill.text.hasPrefix("---\nname: mutation-test-loop\ndescription: "))
    }

    /// A skill is written into a new directory, left alone when it is the same, and never replaced when it differs
    /// unless --force says so (the difference may be the user's own edit).
    @Test func aSkillIsWrittenOnceAndNotReplacedSilently() throws {
        try withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("repo"), home = directory.appendingPathComponent("home")
            for (name, path) in [("claude", ".claude/skills/mutation-test-loop/SKILL.md"), ("codex", ".agents/skills/mutation-test-loop/SKILL.md")] {
                let file = root.appendingPathComponent(path)
                #expect(try AgentInstall.install(name, root: root, home: home, user: false, force: false).outcome == .created(file.path))
                #expect(try String(contentsOf: file, encoding: .utf8) == AgentSkill.text)
                #expect(try AgentInstall.install(name, root: root, home: home, user: false, force: false).outcome == .upToDate(file.path))
                try (AgentSkill.text + "my own note\n").write(to: file, atomically: true, encoding: .utf8)
                #expect(throws: AgentInstall.Failure.self) { try AgentInstall.install(name, root: root, home: home, user: false, force: false) }
                #expect(try String(contentsOf: file, encoding: .utf8).hasSuffix("my own note\n"))
                #expect(try AgentInstall.install(name, root: root, home: home, user: false, force: true).outcome == .updated(file.path))
                #expect(try String(contentsOf: file, encoding: .utf8) == AgentSkill.text)
                // --user: below the home directory that was given, nothing more in the repository
                #expect(try AgentInstall.install(name, root: root, home: home, user: true, force: false).outcome == .created(home.appendingPathComponent(path).path))
            }
            #expect(throws: AgentInstall.Failure.unknownTarget("cursor")) { try AgentInstall.install("cursor", root: root, home: home, user: false, force: false) }
            #expect(throws: AgentInstall.Failure.noUserPlace("agents-md")) { try AgentInstall.install("agents-md", root: root, home: home, user: true, force: false) }
            #expect(AgentInstall.Failure.unknownTarget("cursor").description.contains("agents-md"))
        }
    }

    /// AGENTS.md belongs to the user: it is created when missing, the section is added at its end otherwise, and a
    /// second run replaces only what is between the markers.
    @Test func theSectionInAgentsFileTouchesNothingElse() throws {
        try withTemporaryDirectory { root in
            let file = root.appendingPathComponent("AGENTS.md")
            func install() throws -> AgentInstall.Outcome { try AgentInstall.install("agents-md", root: root, home: root, user: false, force: false).outcome }
            #expect(try install() == .created(file.path))
            let created = try String(contentsOf: file, encoding: .utf8)
            #expect(created.hasPrefix("# AGENTS.md\n\n" + AgentInstall.beginMarker + "\n## Mutation testing"))
            #expect(created.hasSuffix(AgentInstall.endMarker + "\n"))
            #expect(created.contains("`xcmutate agent-guide --task <task>`"))
            #expect(try install() == .upToDate(file.path))

            // A file of the user: the section goes to the end, the rest stays
            try "# Project\n\nUse tabs.\n".write(to: file, atomically: true, encoding: .utf8)
            #expect(try install() == .updated(file.path))
            var text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.hasPrefix("# Project\n\nUse tabs.\n\n" + AgentInstall.beginMarker + "\n"))
            #expect(try install() == .upToDate(file.path))

            // Text after the section, and an older section between the markers: only the section is replaced
            text = text.replacingOccurrences(of: "Do not run `xcmutate accept` without asking.", with: "An older line.") + "\n## After\n\nKeep me.\n"
            try text.write(to: file, atomically: true, encoding: .utf8)
            #expect(try install() == .updated(file.path))
            let replaced = try String(contentsOf: file, encoding: .utf8)
            #expect(replaced.hasPrefix("# Project\n\nUse tabs.\n\n" + AgentInstall.beginMarker))
            #expect(replaced.hasSuffix(AgentInstall.endMarker + "\n\n## After\n\nKeep me.\n"))
            #expect(!replaced.contains("An older line."))
            #expect(replaced.contains("Do not run `xcmutate accept` without asking."))

            // One marker without the other: nothing is guessed
            try (AgentInstall.beginMarker + "\nhalf\n").write(to: file, atomically: true, encoding: .utf8)
            #expect(throws: AgentInstall.Failure.brokenMarkers(path: file.path)) { try install() }
            #expect(try String(contentsOf: file, encoding: .utf8) == AgentInstall.beginMarker + "\nhalf\n")
        }
    }

    /// What `--install` chooses from the project: the skill for a `.claude` folder, the section for an AGENTS.md,
    /// both for both, and a new AGENTS.md for neither. A file named `.claude` is not the folder of Claude Code.
    @Test func installChoosesFromWhatTheProjectHas() throws {
        try withTemporaryDirectory { root in
            #expect(AgentInstall.detect(root: root).targets == ["agents-md"])
            try "".write(to: root.appendingPathComponent(".claude"), atomically: true, encoding: .utf8)
            #expect(AgentInstall.detect(root: root) == AgentInstall.Detection(claudeFolder: false, codexFolder: false, agentsFile: false))
            try FileManager.default.removeItem(at: root.appendingPathComponent(".claude"))
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".claude"), withIntermediateDirectories: true)
            #expect(AgentInstall.detect(root: root).targets == ["claude"])
            try "# Mine\n".write(to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
            #expect(AgentInstall.detect(root: root).targets == ["claude", "agents-md"])
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".agents"), withIntermediateDirectories: true)
            #expect(AgentInstall.detect(root: root).targets == ["claude", "codex", "agents-md"])
            try FileManager.default.removeItem(at: root.appendingPathComponent(".claude"))
            try FileManager.default.removeItem(at: root.appendingPathComponent("AGENTS.md"))
            // Codex skills alone: no AGENTS.md is made
            #expect(AgentInstall.detect(root: root).targets == ["codex"])
            try FileManager.default.removeItem(at: root.appendingPathComponent(".agents"))
            try "# Mine\n".write(to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
            #expect(AgentInstall.detect(root: root).targets == ["agents-md"])
        }
    }

    /// Through the command line, in the four kinds of project and from a subdirectory: the root of the repository,
    /// one line per file on standard output, nothing changed by a second run, nothing written to the home directory
    /// unless --install-for … --user says so, and no change to what `agent-guide` prints alone.
    @Test(.enabled(if: available)) func installThroughTheCommandLine() throws {
        let skill = ".claude/skills/mutation-test-loop/SKILL.md", codexSkill = ".agents/skills/mutation-test-loop/SKILL.md"
        func tool(_ arguments: [String], in directory: URL, home: URL) throws -> (status: Int32, out: String, err: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: try #require(Self.executable))
            process.arguments = arguments
            process.currentDirectoryURL = directory
            var environment = ProcessInfo.processInfo.environment
            environment["HOME"] = home.path
            process.environment = environment
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            let printed = out.fileHandleForReading.readDataToEndOfFile(), complaints = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: printed, as: UTF8.self), String(decoding: complaints, as: UTF8.self))
        }
        for kind in ["claude", "codex", "agents", "both", "all", "neither"] {
            try withRepository { directory in
                let home = directory.appendingPathComponent("a-home"), sub = directory.appendingPathComponent("Sources")
                try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
                if ["claude", "both", "all"].contains(kind) {
                    try FileManager.default.createDirectory(at: directory.appendingPathComponent(".claude"), withIntermediateDirectories: true)
                }
                if ["codex", "all"].contains(kind) {
                    try FileManager.default.createDirectory(at: directory.appendingPathComponent(".agents"), withIntermediateDirectories: true)
                }
                if ["agents", "both", "all"].contains(kind) {
                    try "# Project\n\nUse tabs.\n".write(to: directory.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
                }
                let first = try tool(["agent-guide", "--install"], in: sub, home: home)
                #expect(first.status == 0, "\(kind): \(first.err)")
                #expect(first.err.isEmpty)
                let lines = first.out.split(separator: "\n").map(String.init)
                switch kind {
                case "claude":
                    #expect(lines == ["Found .claude/: wrote the Claude Code skill to \(skill)"])
                case "codex":
                    #expect(lines == ["Found .agents/: wrote the Codex skill to \(codexSkill)", AgentInstall.claudeHint])
                case "agents":
                    #expect(lines == ["Found AGENTS.md: wrote the xcmutate section into AGENTS.md", AgentInstall.claudeHint])
                case "all":
                    #expect(lines == ["Found .claude/: wrote the Claude Code skill to \(skill)", "Found .agents/: wrote the Codex skill to \(codexSkill)",
                                      "Found AGENTS.md: wrote the xcmutate section into AGENTS.md"])
                case "both":
                    #expect(lines == ["Found .claude/: wrote the Claude Code skill to \(skill)", "Found AGENTS.md: wrote the xcmutate section into AGENTS.md"])
                default:
                    #expect(lines.count == 2)
                    #expect(lines.first?.hasPrefix("No .claude/, .agents/ or AGENTS.md") == true)
                    #expect(lines.first?.hasSuffix(": created AGENTS.md with the xcmutate section") == true)
                    #expect(lines.last == AgentInstall.claudeHint)
                }
                let fm = FileManager.default
                #expect(fm.fileExists(atPath: directory.appendingPathComponent(skill).path) == ["claude", "both", "all"].contains(kind))
                #expect(fm.fileExists(atPath: directory.appendingPathComponent(codexSkill).path) == ["codex", "all"].contains(kind))
                #expect(fm.fileExists(atPath: directory.appendingPathComponent("AGENTS.md").path) == ["agents", "both", "all", "neither"].contains(kind))
                if ["agents", "both", "all"].contains(kind) {
                    #expect(try String(contentsOf: directory.appendingPathComponent("AGENTS.md"), encoding: .utf8).hasPrefix("# Project\n\nUse tabs.\n\n" + AgentInstall.beginMarker))
                }
                let second = try tool(["agent-guide", "--install"], in: sub, home: home)
                #expect(second.status == 0)
                #expect(second.out.split(separator: "\n").allSatisfy { $0.hasSuffix("is up to date; nothing was changed") || $0 == AgentInstall.claudeHint })
                #expect(try fm.contentsOfDirectory(atPath: home.path).isEmpty, "--install wrote to the home directory")
            }
        }
        try withRepository { directory in
            let home = directory.appendingPathComponent("a-home")
            // A skill that differs is not replaced, and the other file is still written; the run fails
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(".claude/skills/mutation-test-loop"), withIntermediateDirectories: true)
            try "my own skill\n".write(to: directory.appendingPathComponent(skill), atomically: true, encoding: .utf8)
            try "# Mine\n".write(to: directory.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
            let refused = try tool(["agent-guide", "--install"], in: directory, home: home)
            #expect(refused.status != 0)
            #expect(refused.err.contains("--force"))
            #expect(refused.out == "Found AGENTS.md: wrote the xcmutate section into AGENTS.md\n")
            #expect(try String(contentsOf: directory.appendingPathComponent(skill), encoding: .utf8) == "my own skill\n")
            #expect(try tool(["agent-guide", "--install", "--force"], in: directory, home: home).status == 0)
            #expect(try String(contentsOf: directory.appendingPathComponent(skill), encoding: .utf8) == AgentSkill.text)

            // The explicit forms; --user only with a target, into HOME
            let codex = try tool(["agent-guide", "--install-for", "codex"], in: directory, home: home)
            #expect(codex.out == "Wrote the Codex skill to .agents/skills/mutation-test-loop/SKILL.md\n", "\(codex.err)")
            let user = try tool(["agent-guide", "--install-for", "claude", "--user"], in: directory, home: home)
            #expect(user.status == 0, "\(user.err)")
            #expect(user.out == "Wrote the Claude Code skill to \(home.appendingPathComponent(skill).path)\n")
            #expect(try tool(["agent-guide", "--install", "--user"], in: directory, home: home).status == 64)
            #expect(try tool(["agent-guide", "--user"], in: directory, home: home).status == 64)
            #expect(try tool(["agent-guide", "--install-for", "agents-md", "--user"], in: directory, home: home).status != 0)
            let unknown = try tool(["agent-guide", "--install-for", "somewhere"], in: directory, home: home)
            #expect(unknown.status == 64)
            #expect(unknown.out.isEmpty)
            #expect(unknown.err.contains("The targets are:") && unknown.err.contains("agents-md"))
            #expect(try tool(["agent-guide"], in: directory, home: home).out == AgentGuide.text)
        }
    }
}

// MARK: list --package

extension CommandLineTests {
    /// `list --since … --package <subdirectory>` chooses the files as `run` does: only those below the package. The
    /// keys keep their path from the root; `--package .`, `--root` and file arguments leave the choice as it was.
    @Test(.enabled(if: available)) func listWithPackageNarrowsToThePackage() throws {
        try withTemporaryDirectory("xcmutate-cli") { directory in
            try git(["init", "-q", "."], in: directory)
            for path in ["Shop/Sources/Shop/Price.swift", "App/Cart.swift"] {
                let url = directory.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "func keep(_ a: Int) -> Bool {\n    return a == 0\n}\n".write(to: url, atomically: true, encoding: .utf8)
            }
            try git(["add", "-A"], in: directory)
            try git(["commit", "-q", "-m", "init"], in: directory)
            try change("Shop/Sources/Shop/Price.swift", in: directory)
            try change("App/Cart.swift", in: directory)
            func files(_ arguments: [String], in cwd: URL? = nil) throws -> Set<String> {
                let result = try run(["list", "--since", "HEAD", "--keys"] + arguments, in: cwd ?? directory)
                try #require(result.status == 0, "\(result.output)")
                return Set(result.output.split(separator: "\n").compactMap { line -> String? in
                    guard line.contains(": ["), let colon = line.range(of: ".swift:") else { return nil }
                    return String(line[..<colon.lowerBound]) + ".swift"
                })
            }
            let both: Set = ["Shop/Sources/Shop/Price.swift", "App/Cart.swift"]
            #expect(try files([]) == both)
            #expect(try files(["--package", "Shop"]) == ["Shop/Sources/Shop/Price.swift"])
            // From inside the package, as the path is given relative to the current directory
            #expect(try files(["--package", "."], in: directory.appendingPathComponent("Shop")) == ["Shop/Sources/Shop/Price.swift"])
            #expect(try files(["--package", "."]) == both)
            #expect(try files(["--package", "Shop", "--root", "."]) == both)
            let keys = try run(["list", "--since", "HEAD", "--keys", "--package", "Shop"], in: directory)
            #expect(keys.output.contains("  Shop/Sources/Shop/Price.swift::added(_:)::"))
            let missing = try run(["list", "--since", "HEAD", "--package", "Nowhere"], in: directory)
            #expect(missing.status == 64)
            #expect(missing.output.contains("--package Nowhere does not exist"))
        }
    }

    /// `merge` reads the shard of each JSON report as data: a count, an index or a number of candidates that no run
    /// writes ends with a message and the exit status of a merge error, not a trap, and a huge count is not gone
    /// through.
    @Test(.enabled(if: Self.available)) func mergeRefusesMalformedShards() throws {
        try withTemporaryDirectory("xcmutate-cli") { directory in
            let data = try JSONEncoder().encode(JSONReport(report: ShardTests.shard(1, of: 1)))
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let cases: [(String, [String: Any], String)] = [
                ("zero", ["count": 0], "its shard count is 0"),
                ("index", ["index": 3, "count": 2], "it is shard 3 of 2"),
                ("candidates", ["candidates": -1], "its split was of -1 mutants"),
                ("huge", ["count": Int.max], "\(Int.max - 1) shards are missing (the first: 2, 3, "),
            ]
            for (name, fields, message) in cases {
                var report = object
                var shard = try #require(report["shard"] as? [String: Any])
                shard.merge(fields) { $1 }
                report["shard"] = shard
                let url = directory.appendingPathComponent("\(name).json")
                try JSONSerialization.data(withJSONObject: report).write(to: url)
                let result = try run(["merge", url.path], in: directory)
                #expect(result.status == ExitCodes.infrastructure, "\(name): \(result.output)")
                #expect(result.output.contains("merge: "), "\(name): \(result.output)")
                #expect(result.output.contains(message), "\(name): \(result.output)")
            }
        }
    }

    /// `merge` of generated JSON reports (#475): a shard that was interrupted and one that reached its time limit make
    /// a partial report and exit 130, with a gate and without, in either order; two shards that reached their time
    /// limit end like one run that did (no gate: 0; a gate that cannot be confirmed: 7).
    @Test(.enabled(if: Self.available)) func mergeKeepsAnInterruptOverATimeLimit() throws {
        try withTemporaryDirectory("xcmutate-cli") { directory in
            let first = ShardTests.keys.filter { ShardAssignment.share(of: $0, count: 2) == 0 }.prefix(1)
            let second = ShardTests.keys.filter { ShardAssignment.share(of: $0, count: 2) == 1 }.prefix(1)
            func write(_ name: String, _ report: RunReport) throws -> String {
                let url = directory.appendingPathComponent(name)
                try JSONEncoder().encode(JSONReport(report: report)).write(to: url)
                return url.path
            }
            let signal = try write("signal.json", ShardTests.shard(1, of: 2, pending: Set(first), end: .signal))
            let deadline = try write("deadline.json", ShardTests.shard(2, of: 2, pending: Set(second), end: .timeLimit))
            let deadline1 = try write("deadline-1.json", ShardTests.shard(1, of: 2, pending: Set(first), end: .timeLimit))
            for (inputs, gate, status) in [([signal, deadline], [String](), ExitCodes.interrupted), ([deadline, signal], [], ExitCodes.interrupted),
                                           ([signal, deadline], ["--fail-on-survived"], ExitCodes.interrupted),
                                           ([deadline, signal], ["--fail-under", "50"], ExitCodes.interrupted),
                                           ([deadline1, deadline], [], 0), ([deadline1, deadline], ["--fail-on-survived"], ExitCodes.incomplete)] {
                let output = directory.appendingPathComponent("merged.json")
                let agentOutput = directory.appendingPathComponent("agent.json")
                for url in [output, agentOutput] { try? FileManager.default.removeItem(at: url) }
                let result = try run(["merge"] + inputs + gate + ["--report", "json:\(output.path)", "--report", "agent:\(agentOutput.path)"], in: directory)
                #expect(result.status == status, "\(inputs) \(gate): \(result.output)")
                let data = try #require(FileManager.default.contents(atPath: output.path), "\(inputs) \(gate): no report")
                let merged = try JSONDecoder().decode(RunReport.self, from: data)
                #expect(merged.interrupted)
                #expect(Set(merged.pendingKeys) == Set(first + second))
                #expect(merged.results.count == ShardTests.keys.count - 2)
                let agentData = try #require(FileManager.default.contents(atPath: agentOutput.path), "\(inputs) \(gate): no agent report")
                let agent = try #require(try JSONSerialization.jsonObject(with: agentData) as? [String: Any])
                let reasons = agent["incompleteReasons"] as? [String] ?? []
                if status == ExitCodes.interrupted {
                    #expect(merged.timeLimitReached == nil)
                    #expect(merged.warnings.contains { $0.kind == "shardStopped" && $0.message.hasPrefix("Shard 2 of 2 reached its time limit") })
                    #expect(reasons.contains("interrupted") && !reasons.contains("timeLimit"), "\(reasons)")
                    #expect(result.output.contains("interrupted"), "\(result.output)")
                } else {
                    #expect(reasons.contains("timeLimit") && !reasons.contains("interrupted"), "\(reasons)")
                    #expect(merged.timeLimitReached == true)
                    #expect(!merged.warnings.contains { $0.kind == "shardStopped" })
                }
            }
        }
    }

    /// `merge`s at the same time with one `--history` file (#654) each append their line whole, once; a history that
    /// cannot be appended to is a warning, and the exit status stays that of the gate.
    @Test(.enabled(if: Self.available)) func mergesAppendToOneHistoryAtTheSameTime() throws {
        try withTemporaryDirectory("xcmutate-cli") { directory in
            let survivor = ShardTests.keys.first { ShardAssignment.share(of: $0, count: 2) == 0 }!
            try JSONEncoder().encode(JSONReport(report: ShardTests.shard(1, of: 2, survived: [survivor]))).write(to: directory.appendingPathComponent("a.json"))
            try JSONEncoder().encode(JSONReport(report: ShardTests.shard(2, of: 2))).write(to: directory.appendingPathComponent("b.json"))
            let processes = try (1...6).map { index in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: try #require(Self.executable))
                process.arguments = ["merge", "a.json", "b.json", "--report", "json:out-\(index).json", "--history", "history.jsonl", "--fail-on-survived"]
                process.currentDirectoryURL = directory
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                return process
            }
            for process in processes { try process.run() }
            for process in processes {
                process.waitUntilExit()
                #expect(process.terminationStatus == ExitCodes.survived)
            }
            let text = String(decoding: try #require(FileManager.default.contents(atPath: directory.appendingPathComponent("history.jsonl").path)), as: UTF8.self)
            let read = ScoreHistory.read(text)
            #expect(read.entries.count == 6 && read.unreadable == 0, "\(text)")
            #expect(text.split(separator: "\n", omittingEmptySubsequences: false).count == 7, "\(text)")
            // A directory at the path of the history: warned about, and the gate decides the exit status
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("history-dir"), withIntermediateDirectories: true)
            let warned = try run(["merge", "a.json", "b.json", "--report", "json:out.json", "--history", "history-dir", "--fail-on-survived"], in: directory)
            #expect(warned.status == ExitCodes.survived, "\(warned.output)")
            #expect(warned.output.contains("--history: could not append to"), "\(warned.output)")
        }
    }

    /// `merge` refuses an output at the path of an input or of another output before it reads or writes anything
    /// (#648): exit status 64, the inputs unchanged, no report and no line of history. Distinct paths keep the result
    /// of the gate, and a shard given twice the merge error.
    @Test(.enabled(if: Self.available)) func mergeRefusesOutputsAtItsInputs() throws {
        try withTemporaryDirectory("xcmutate-cli") { directory in
            func write(_ name: String, _ report: RunReport) throws -> Data {
                let data = try JSONEncoder().encode(JSONReport(report: report))
                try data.write(to: directory.appendingPathComponent(name))
                return data
            }
            let survivor = ShardTests.keys.first { ShardAssignment.share(of: $0, count: 2) == 0 }!
            let a = try write("a.json", ShardTests.shard(1, of: 2, survived: [survivor]))
            let b = try write("b.json", ShardTests.shard(2, of: 2))
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link.json"), withDestinationURL: directory.appendingPathComponent("a.json"))
            func contents(_ name: String) -> Data? { FileManager.default.contents(atPath: directory.appendingPathComponent(name).path) }
            func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) }
            for (given, message) in [
                (["--report", "json:a.json"], "--report json and the shard report a.json name the same file"),
                (["--report", "json:out", "--report", "markdown:out"], "--report json and --report markdown name the same file"),
                (["--history", "out.json", "--report", "json:out.json"], "--history and --report json name the same file"),
                (["--history", "link.json", "--fail-on-survived"], "--history and the shard report a.json name the same file"),
                (["--baseline", "a.json", "--report", "json:link.json"], "--report json and the shard report a.json name the same file"),
            ] {
                let result = try run(["merge", "a.json", "b.json"] + given, in: directory)
                #expect(result.status == 64, "\(given): \(result.output)")
                #expect(result.output.contains(message), "\(given): \(result.output)")
                #expect(contents("a.json") == a && contents("b.json") == b, "\(given)")
                #expect(!exists("out") && !exists("out.json") && !exists("report"), "\(given)")
            }
            // A shard at the default path of the json report of --reporter json
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("report"), withIntermediateDirectories: true)
            try a.write(to: directory.appendingPathComponent("report/mutation.json"))
            let atDefault = try run(["merge", "report/mutation.json", "b.json", "--reporter", "json"], in: directory)
            #expect(atDefault.status == 64, "\(atDefault.output)")
            #expect(atDefault.output.contains("the json report of --reporter json and the shard report report/mutation.json name the same file"), "\(atDefault.output)")
            #expect(contents("report/mutation.json") == a)
            // Distinct paths: the reports, one line of history and the exit status of the gate
            let valid = try run(["merge", "a.json", "b.json", "--report", "json:out.json", "--history", "history.jsonl", "--fail-on-survived"], in: directory)
            #expect(valid.status == ExitCodes.survived, "\(valid.output)")
            #expect(exists("out.json"))
            #expect(contents("history.jsonl").map { String(decoding: $0, as: UTF8.self).split(separator: "\n").count } == 1)
            #expect(try run(["merge", "a.json", "b.json", "--report", "json:out.json"], in: directory).status == 0)
            // A shard given twice, through two paths, is still the merge's error
            let twice = try run(["merge", "a.json", "link.json", "b.json", "--report", "json:twice.json"], in: directory)
            #expect(twice.status == ExitCodes.infrastructure, "\(twice.output)")
            #expect(twice.output.contains("merge: shard 1 is given twice"), "\(twice.output)")
            #expect(!exists("twice.json"))
        }
    }
}

// MARK: agent-guide --task

extension CommandLineTests {
    /// The lines of `text` from the line `heading` up to the next heading of any level (outside code blocks).
    private static func section(_ heading: String, in text: String) -> String? {
        var lines: [Substring] = [], inside = false, fenced = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("```") { fenced.toggle() }
            let headingLevel = fenced || line.hasPrefix("```") ? 0 : line.prefix { $0 == "#" }.count
            if inside, headingLevel > 0, line.dropFirst(headingLevel).hasPrefix(" ") { break }
            if line == heading { inside = true }
            if inside { lines.append(line) }
        }
        return inside ? lines.joined(separator: "\n").trimmingCharacters(in: .newlines) : nil
    }

    /// Every task shares the safeguards of the guide; the sections it takes from the guide start with the guide's
    /// text, so a task never holds an older copy of a step.
    @Test func everyTaskKeepsTheSafeguardsAndTheGuidesText() throws {
        #expect(AgentTasks.all.map(\.name) == ["review", "repair", "explain", "resume", "setup", "ci"])
        for task in AgentTasks.all {
            let text = task.text
            #expect(text.hasPrefix("# xcmutate: "), "\(task.name)")
            #expect(text.hasSuffix("\n") && !text.hasSuffix("\n\n"), "\(task.name)")
            #expect(text.range(of: #"(?m)^<!-- (part|task|use|guide): "#, options: .regularExpression) == nil, "\(task.name): an instruction for the script was left in the text")
            for safeguard in ["Do not change production code", "Do not run `xcmutate accept` on your own",
                              "Do not start a run that you expect to take more than 15 minutes without asking first",
                              "Do not create, erase or delete simulators", "`--confirm-kills none`",
                              "Do not commit, push or open a pull request unless the user asked for it",
                              "keep its numbers"] {
                #expect(text.contains(safeguard), "\(task.name) lacks: \(safeguard)")
            }
            for heading in text.split(separator: "\n").map(String.init) where heading.range(of: #"^#{2,3} "#, options: .regularExpression) != nil {
                guard let inGuide = Self.section(heading, in: AgentGuide.text) else { continue }
                let inTask = try #require(Self.section(heading, in: text))
                #expect(inTask.hasPrefix(inGuide), "\(task.name): \(heading) differs from the guide's; run scripts/generate-agent-guide.py")
            }
        }
        // repair is the guide's procedure, all of it
        let repair = try #require(AgentTaskIndex.task(named: "repair")).text
        for heading in AgentGuide.text.split(separator: "\n").filter({ $0.hasPrefix("## ") }) {
            #expect(repair.contains("\n" + heading + "\n"), "repair lacks \(heading)")
        }
        #expect(AgentTaskIndex.task(named: "Review") == nil && AgentTaskIndex.task(named: "") == nil)
    }

    /// The tasks that end in a report stop before any edit: no step that writes tests, accepts a mutant or writes the
    /// config file. The repair task checks each gap again, keeps the stop for a disagreement with the specification
    /// and for unknown keys.
    @Test func reviewAndExplanationEndBeforeAnyEditAndRepairChecksAgain() throws {
        let editing = ["## 5. Close the gaps", "## 6. Check each gap again", "## 7. Mutants that no test can detect",
                       "### A config file for the repository", "xcmutate init --yes", "xcmutate accept '<key>'", "Write new tests"]
        for name in ["review", "explain", "resume", "ci"] {
            let text = try #require(AgentTaskIndex.task(named: name)).text
            for step in editing { #expect(!text.contains(step), "\(name) holds an editing step: \(step)") }
        }
        let review = try #require(AgentTaskIndex.task(named: "review")).text
        #expect(review.contains("This task changes no file of the repository"))
        #expect(review.contains("## D. Report, then stop"))
        #expect(try #require(review.components(separatedBy: "\n## ").last).hasPrefix("D. Report, then stop"), "the report is the last step of review")
        #expect(review.contains("Do not write the tests"))
        // The evidence of CI: applicable, stale or incomplete; and a diff of tests only
        for phrase in ["`commit.sha` of `mutation.json` is the head commit", "is stale", "`commit.dirty` is false",
                       "`complete` of `agent.json` is true", "The reports do not record the ref that `--since` was given", "The change has only tests", "test-only-pull-requests: compare",
                       "xcmutate list --since <base>", "--max-mutants 50 --time-limit 20m"] {
            #expect(review.contains(phrase), "review lacks: \(phrase)")
        }
        let explain = try #require(AgentTaskIndex.task(named: "explain")).text
        #expect(explain.contains("Do not run the tests for it") && explain.contains("This task changes no file of the repository"))
        #expect(!explain.contains("xcmutate run "), "explain runs no mutants")
        for phrase in ["`commit.sha` and `commit.dirty`", "`interrupted` and `pendingCount`", "xcmutate show '<key>'"] {
            #expect(explain.contains(phrase), "explain lacks: \(phrase)")
        }
        let resume = try #require(AgentTaskIndex.task(named: "resume")).text
        for phrase in ["with `--resume` added", "> \"$OUT/agent-resumed.json\"", "only `sampled`, has nothing to continue",
                       "Do not start a new full run in its place without asking"] {
            #expect(resume.contains(phrase), "resume lacks: \(phrase)")
        }
        let repair = try #require(AgentTaskIndex.task(named: "repair")).text
        for phrase in ["--only '<key>'", "--retry-unresolved \"$OUT/report.json\"", "decide which is right: the code as it is, or the mutant",
                       "the run warns `unknownKey`", "leave out `--profile pr` when its profile holds one of them"] {
            #expect(repair.contains(phrase), "repair lacks: \(phrase)")
        }
        let setup = try #require(AgentTaskIndex.task(named: "setup")).text
        #expect(setup.contains("### A config file for the repository") && setup.contains("Run it only when the user agrees"))
        #expect(!setup.contains("## 5. Close the gaps"))
    }

    /// The fields that the review, explain and resume tasks decide by are the ones the reports carry, for a report
    /// that applies, one of another commit, one that is incomplete (a sample) and one of an interrupted run.
    @Test func theTasksDecideByFieldsThatTheReportsCarry() throws {
        func reports(_ change: (inout RunReport) -> Void) throws -> (full: [String: Any], agent: [String: Any]) {
            var report = ConfigJournalAndReportTests.report([(.survived, "App/Cart.swift"), (.killed, "App/Cart.swift")])
            report.scope = "diff"
            report.commit = RunReport.Commit(sha: "1111111111111111111111111111111111111111", dirty: false)
            change(&report)
            let full = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any])
            let agent = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(AgentReport(report: report))) as? [String: Any])
            return (full, agent)
        }
        let applicable = try reports { _ in }
        let commit = try #require(applicable.full["commit"] as? [String: Any])
        #expect(commit["sha"] as? String == "1111111111111111111111111111111111111111" && commit["dirty"] as? Bool == false)
        #expect(applicable.agent["scope"] as? String == "diff" && applicable.agent["complete"] as? Bool == true)
        let stale = try reports { $0.commit = RunReport.Commit(sha: "2222222222222222222222222222222222222222", dirty: true) }
        #expect((stale.full["commit"] as? [String: Any])?["sha"] as? String != commit["sha"] as? String)
        #expect((stale.full["commit"] as? [String: Any])?["dirty"] as? Bool == true)
        let sampled = try reports { $0.sampling = RunReport.Sampling(limit: 2, candidates: 9, omittedKeys: ["k1", "k2"]) }
        #expect(sampled.agent["complete"] as? Bool == false)
        #expect(sampled.agent["incompleteReasons"] as? [String] == ["sampled"])
        #expect(sampled.agent["interrupted"] as? Bool == false)
        let interrupted = try reports { $0.interrupted = true; $0.pendingKeys = ["k3", "k4", "k5"] }
        #expect(interrupted.agent["interrupted"] as? Bool == true && interrupted.agent["pendingCount"] as? Int == 3)
        #expect(interrupted.agent["incompleteReasons"] as? [String] == ["interrupted"])
        let cut = try reports { $0.interrupted = true; $0.timeLimitReached = true; $0.pendingKeys = ["k3"] }
        #expect(cut.agent["incompleteReasons"] as? [String] == ["timeLimit"])
        // Each field is named by the tasks that decide by it
        let review = try #require(AgentTaskIndex.task(named: "review")).text
        let explain = try #require(AgentTaskIndex.task(named: "explain")).text
        let resume = try #require(AgentTaskIndex.task(named: "resume")).text
        for field in ["`commit.sha`", "`commit.dirty`", "`scope`", "`complete`", "`incompleteReasons`"] { #expect(review.contains(field), "review: \(field)") }
        for field in ["`commit.sha`", "`complete`", "`incompleteReasons`", "`interrupted`", "`pendingCount`"] { #expect(explain.contains(field), "explain: \(field)") }
        for field in ["`interrupted`", "`incompleteReasons`", "`timeLimit`", "`pendingCount`", "`sampled`"] { #expect(resume.contains(field), "resume: \(field)") }
    }

    /// A change of tests only has no mutant: `list --since` says 0, which the review task explains instead of
    /// reporting the tests as sufficient.
    @Test(.enabled(if: available)) func aChangeOfTestsOnlyCountsNoMutants() throws {
        try withRepository { directory in
            let test = directory.appendingPathComponent("Tests/AppTests/ATests.swift")
            try FileManager.default.createDirectory(at: test.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "import XCTest\nfinal class ATests: XCTestCase {\n    func testKeep() { XCTAssertTrue(keep(0) == true) }\n}\n".write(to: test, atomically: true, encoding: .utf8)
            let result = try run(["list", "--since", "HEAD"], in: directory)
            #expect(result.status == 0, "\(result.output)")
            #expect(result.output.hasPrefix("0 mutants") || result.output.contains("\n0 mutants"), "\(result.output)")
        }
        let review = try #require(AgentTaskIndex.task(named: "review")).text
        #expect(review.contains("When it says 0 mutants, find out why before you report"))
    }

    /// The requests of the skill's index, in English and Japanese, lead to the task whose procedure fits them; the
    /// skill and the section of AGENTS.md name every task and no other. (Which task an agent chooses for a prompt
    /// needs a model; this checks the text it chooses by.)
    @Test func theIndexRoutesRepresentativeRequests() throws {
        let rows = AgentSkill.text.split(separator: "\n").filter { $0.hasPrefix("| ") && $0.hasSuffix("` |") }
        func task(for request: String) -> String? {
            rows.first { $0.contains(request) }.flatMap { $0.split(separator: "`").dropLast().last.map(String.init) }
        }
        let requests = ["are this PR's tests sufficient?": "review", "このPRのテスト十分？": "review",
                        "テストの抜けを直して": "repair", "Add tests for the gaps": "repair",
                        "この結果どういう意味？": "explain", "Continue a run": "resume", "Set up xcmutate": "setup", "Run xcmutate in CI": "ci"]
        for (request, expected) in requests {
            #expect(task(for: request) == expected, "\(request)")
        }
        let names = Set(AgentTasks.all.map(\.name))
        #expect(Set(rows.compactMap { $0.split(separator: "`").dropLast().last.map(String.init) }) == names)
        for prompt in ["このPRのテスト十分？", "テストの抜けを直して", "この結果どういう意味？"] {
            #expect(AgentSkill.text.split(separator: "\n").first { $0.hasPrefix("description: ") }?.contains(prompt) == true, "the skill's description lacks \(prompt)")
        }
        for name in names {
            #expect(AgentInstall.agentsSection.contains("- `\(name)`: "), "the AGENTS.md section lacks \(name)")
        }
        #expect(AgentSkill.text.contains("xcmutate agent-guide --task <task>") && AgentInstall.agentsSection.contains("`xcmutate agent-guide --task <task>`"))
        // A tool older than the skill: the fallback keeps a review free of edits
        #expect(AgentSkill.text.contains("If the tool does not know `--task`"))
    }

    /// Through the command line: each task byte for byte, an unknown task and --task with --install refused (64),
    /// nothing written.
    @Test(.enabled(if: available)) func taskThroughTheCommandLine() throws {
        let executable = try #require(Self.executable)
        try withTemporaryDirectory { directory in
            // Standard error goes to a file: with two pipes read one after the other, a child that fills the second
            // one while the first is read never ends (a pipe's buffer is small on a loaded machine)
            let errors = Scratch.unique("agent-task-errors")
            defer { try? FileManager.default.removeItem(at: errors) }
            func tool(_ arguments: [String]) throws -> (status: Int32, out: Data, err: String) {
                FileManager.default.createFile(atPath: errors.path, contents: nil)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.currentDirectoryURL = directory
                let out = Pipe(), err = try FileHandle(forWritingTo: errors)
                defer { try? err.close() }
                process.standardOutput = out
                process.standardError = err
                try process.run()
                let printed = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (process.terminationStatus, printed, try String(contentsOf: errors, encoding: .utf8))
            }
            for task in AgentTasks.all {
                let result = try tool(["agent-guide", "--task", task.name])
                #expect(result.status == 0 && result.out == Data(task.text.utf8) && result.err.isEmpty, "\(task.name)")
            }
            let unknown = try tool(["agent-guide", "--task", "fix"])
            #expect(unknown.status == 64 && unknown.out.isEmpty)
            #expect(unknown.err.contains("no such task") && unknown.err.contains("review "))
            #expect(try tool(["agent-guide", "--task", "review", "--install"]).status == 64)
            #expect(try tool(["agent-guide", "--task", "review", "--install-for", "claude"]).status == 64)
            #expect(try tool(["agent-guide", "--help"]).out.count > 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    // MARK: - The work directory stays locked until the reports are written (#650)

    /// `run` started with the pause of the debug build before its reports: the process, the file of its output, and
    /// the directory of the pause (`paused` appears there once the run has returned; `resume` lets it write).
    private func startPaused(_ arguments: [String], in directory: URL, environment extra: [String: String] = [:]) throws -> (Process, URL, URL) {
        let pause = directory.appendingPathComponent(".build/pause-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: pause, withIntermediateDirectories: true)
        let output = pause.appendingPathComponent("output.txt")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try #require(Self.executable))
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = ProcessInfo.processInfo.environment.merging(extra.merging(["XCMUTATE_TEST_PAUSE_BEFORE_REPORTS": pause.path]) { $1 }) { $1 }
        let handle = try FileHandle(forWritingTo: output)
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        try process.run()
        return (process, output, pause)
    }

    /// Waits until the run has reached the pause (or has ended without reaching it, which fails the test).
    private func waitForPause(_ process: Process, _ pause: URL, _ output: URL) throws {
        let paused = pause.appendingPathComponent("paused").path
        let deadline = Date().addingTimeInterval(300)
        while !FileManager.default.fileExists(atPath: paused) {
            if !process.isRunning || Date() > deadline {
                if process.isRunning { process.terminate() }
                Issue.record("the run did not reach the pause before its reports: \((try? String(contentsOf: output, encoding: .utf8)) ?? "")")
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func resume(_ process: Process, _ pause: URL, _ output: URL) -> (status: Int32, output: String) {
        FileManager.default.createFile(atPath: pause.appendingPathComponent("resume").path, contents: nil)
        process.waitUntilExit()
        return (process.terminationStatus, (try? String(contentsOf: output, encoding: .utf8)) ?? "")
    }

    /// A given --work-dir: after the run has returned and before its report is written, another lock request finds
    /// the directory busy and `clean` skips it; after the report, the directory can be locked and removed, and stays removed.
    @Test(.enabled(if: available)) func aGivenWorkDirectoryStaysLockedUntilTheReportsAreWritten() throws {
        try withRepository { directory in
            let work = directory.appendingPathComponent(".build/work")
            let (process, output, pause) = try startPaused(runArguments(directory, ["--since", "HEAD", "--reporter", "json"]), in: directory)
            try waitForPause(process, pause, output)
            #expect(throws: WorkDirectoryLock.Busy.self) { _ = try WorkDirectoryLock.acquire(work, purpose: "test") }
            let clean = try run(["clean", "--work-dir", work.path], in: directory)
            #expect(clean.status == 2, "\(clean.output)")
            #expect(clean.output.contains("skipped: a xcmutate run is using it"), "\(clean.output)")
            #expect(FileManager.default.fileExists(atPath: work.path))
            let finished = resume(process, pause, output)
            #expect(finished.status == 0, "\(finished.output)")
            #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("report/mutation.json").path), "\(finished.output)")
            // Free again, and removed for good: nothing writes into it any more (the removal looks for the lock files
            // of xcodebuild in an empty directory, not in the temporary directory, which `clean` would list)
            let lock = try WorkDirectoryLock.acquire(work, purpose: "test", createDirectory: false)
            let temporary = directory.appendingPathComponent(".build/temporary")
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            let removal: () throws -> Void = { try WorkDirectoryInfo.remove(work, holding: lock) }
            try PackageLockFiles.$directoryForTests.withValue(temporary, operation: removal)
            lock.release()
            #expect(!FileManager.default.fileExists(atPath: work.path))
        }
    }

    /// The default work directory: while the first run waits before its reports, the directory it took is busy and a
    /// choice of the directory for another run takes the next slot; afterwards the first one is free again.
    #if os(macOS)
    @Test(.enabled(if: available)) func theDefaultWorkDirectoryStaysLockedUntilTheReportsAreWritten() throws {
        try withRepository { directory in
            let home = directory.appendingPathComponent(".build/home")
            let cache = home.appendingPathComponent("Library/Caches/" + ToolNaming.cacheDirectoryName)
            var arguments = runArguments(directory, ["--since", "HEAD", "--reporter", "json"])
            let option = try #require(arguments.firstIndex(of: "--work-dir"))
            arguments.removeSubrange(option...option + 1)
            let (process, output, pause) = try startPaused(arguments, in: directory, environment: ["CFFIXED_USER_HOME": home.path, "HOME": home.path])
            try waitForPause(process, pause, output)
            let first = WorkDirectoryInfo.defaultDirectory(forRoot: directory, cacheRoot: cache)
            #expect(WorkDirectoryLock.isHeld(first))
            let other = try WorkDirectoryInfo.choose(forRoot: directory, cacheRoot: cache)
            #expect(other.directory != first)
            #expect(other.notes.contains { $0.contains("is in use by another") }, "\(other.notes)")
            other.lock.release()
            let finished = resume(process, pause, output)
            #expect(finished.status == 0, "\(finished.output)")
            #expect(finished.output.contains(first.appendingPathComponent("report/mutation.json").path), "\(finished.output)")
            #expect(!WorkDirectoryLock.isHeld(first))
            let again = try WorkDirectoryInfo.choose(forRoot: directory, cacheRoot: cache)
            #expect(again.directory == first)
            again.lock.release()
        }
    }
    #endif

    /// A report that cannot be written stops the command, and leaves the work directory free.
    @Test(.enabled(if: available)) func aReportThatCannotBeWrittenLeavesTheWorkDirectoryFree() throws {
        try withRepository { directory in
            let work = directory.appendingPathComponent(".build/work")
            let blocked = directory.appendingPathComponent(".build/blocked")
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
            let result = try run(runArguments(directory, ["--since", "HEAD", "--report", "json:\(blocked.path)"]), in: directory)
            #expect(result.status != 0, "\(result.output)")
            let lock = try WorkDirectoryLock.acquire(work, purpose: "test", createDirectory: false)
            lock.release()
        }
    }
}
