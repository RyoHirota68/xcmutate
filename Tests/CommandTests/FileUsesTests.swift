import ArgumentParser
import Foundation
import MutatorRunner
@testable import xcmutate
import Testing

/// How `FileUses` tells files apart and which pairs of uses it refuses (#477), on paths and lists made here.
/// CommandValidationTests checks the same through the command line.
@Suite struct FileUsesTests {
    func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-fileuses-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func descriptorsAsTypedAreNoFiles() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("open.txt")
        try Data("x".utf8).write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        // What the descriptor leads to is a regular file, and it is still left out, as typed
        #expect(FileUses.identity(of: URL(fileURLWithPath: "/dev/fd/\(handle.fileDescriptor)")) == nil)
        #expect(FileUses.identity(of: URL(fileURLWithPath: "/proc/self/fd/\(handle.fileDescriptor)")) == nil)
        #expect(FileUses.identity(of: file) != nil)
    }

    @Test func pathsAreResolvedOneComponentAtATime() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let canonical = FileUses.resolved(directory.path)
        // Empty components and `.` add nothing, also in a part that does not exist
        let missing = "/xcmutate-missing-\(UUID().uuidString)"
        #expect(FileUses.resolved(missing + "//a/./b") == missing + "/a/b")
        // A link's target with an empty component
        try FileManager.default.createDirectory(atPath: canonical + "/sub", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: canonical + "/link", withDestinationPath: "sub//file")
        #expect(FileUses.resolved(canonical + "/link") == canonical + "/sub/file")
        // At most 40 links are followed: a chain of 41 stops at its last link, one of 40 reaches the target
        for index in 0...40 {
            try FileManager.default.createSymbolicLink(atPath: canonical + "/l\(index)", withDestinationPath: index == 40 ? "target" : "l\(index + 1)")
        }
        #expect(FileUses.resolved(canonical + "/l1") == canonical + "/target")
        #expect(FileUses.resolved(canonical + "/l0") == canonical + "/l40")
    }

    /// The progress file that a run leaves out of what --resume compares (`RunConfiguration.progressFile`) is the file
    /// that `ProgressRecorder.open` writes through the path as given, relative or absolute, also with `..` after a
    /// symbolic link to a directory: Foundation drops `..` by its text from a relative path only (#647).
    @Test(arguments: [true, false])
    func theProgressFileLeftOutIsTheOneThatIsWritten(relative: Bool) throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let canonical = FileUses.resolved(directory.path)
        try FileManager.default.createDirectory(atPath: canonical + "/build/out/sub", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: canonical + "/logs", withDestinationPath: "build/out/sub")
        let cwd = URL(fileURLWithPath: directory.path, isDirectory: true)
        let given = URL(fileURLWithPath: relative ? "logs/../progress.jsonl" : directory.path + "/logs/../progress.jsonl", relativeTo: cwd)
        let recorder = ProgressRecorder()
        try recorder.open(given, append: false)
        recorder.finish(exitCode: 0)
        let leftOut = FileUses.written(given)
        #expect(FileManager.default.fileExists(atPath: leftOut.path))
        // No other file of that name was written
        let candidates = [canonical + "/progress.jsonl", canonical + "/build/out/progress.jsonl"]
        #expect(candidates.filter { FileManager.default.fileExists(atPath: $0) } == [leftOut.path])
    }

    /// A progress file that is itself a link keeps its own path (git lists the link so); its directory is resolved.
    @Test func aProgressFileThatIsALinkKeepsItsOwnPath() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let canonical = FileUses.resolved(directory.path)
        try FileManager.default.createDirectory(atPath: canonical + "/out", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: canonical + "/progress.jsonl", withDestinationPath: "out/p.jsonl")
        try FileManager.default.createSymbolicLink(atPath: canonical + "/dir", withDestinationPath: "out")
        #expect(FileUses.written(URL(fileURLWithPath: directory.path + "/progress.jsonl")).path == canonical + "/progress.jsonl")
        #expect(FileUses.written(URL(fileURLWithPath: directory.path + "/dir/p.jsonl")).path == canonical + "/out/p.jsonl")
    }

    /// A path that ends in ".." names the directory above, resolved as a whole: not a file ".." in a directory.
    @Test func aPathEndingInTwoDotsIsResolvedAsAWhole() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let canonical = FileUses.resolved(directory.path)
        try FileManager.default.createDirectory(atPath: canonical + "/out/sub", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: canonical + "/dir", withDestinationPath: "out/sub")
        #expect(FileUses.written(URL(fileURLWithPath: directory.path + "/dir/..")).path == canonical + "/out")
    }

    @Test func casesOfFilesThatDoNotExistFollowTheVolume() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ignoresCase = try directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false
        let uses = [FileUse(role: "--history", url: directory.appendingPathComponent("Out.jsonl"), access: .write),
                    FileUse(role: "--progress-file", url: directory.appendingPathComponent("out.jsonl"), access: .write)]
        #expect((FileUses.conflict(among: uses) != nil) == ignoresCase)
    }

    @Test func everyPairIsCompared() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let x = directory.appendingPathComponent("x.json"), y = directory.appendingPathComponent("y.json")
        func use(_ role: String, _ url: URL, _ access: FileUse.Access, format: String? = nil) -> FileUse {
            FileUse(role: role, url: url, access: access, format: format)
        }
        let stdout = URL(fileURLWithPath: "/dev/stdout")
        // A use that is no file, and a pair that differs, before the pair in conflict
        #expect(FileUses.conflict(among: [use("--report text", stdout, .write), use("--baseline-report", x, .read), use("--history", x, .write)]) != nil)
        #expect(FileUses.conflict(among: [use("--baseline-report", x, .read), use("--history", y, .write), use("--report json", x, .write)]) != nil)
        // A pair that is allowed (not involving the role, two inputs, two reports of one format), then one that is not,
        // with the same first use
        #expect(FileUses.conflict(among: [use("A", x, .write), use("B", x, .read), use("C", x, .read)], involving: "C") != nil)
        #expect(FileUses.conflict(among: [use("A", x, .read), use("B", x, .read), use("C", x, .write)], involving: "A") != nil)
        #expect(FileUses.conflict(among: [use("A", x, .write, format: "json"), use("B", x, .write, format: "json"), use("C", x, .write)],
                                  involving: "A") != nil)
        // A pair in conflict that does not involve the role is left out, whichever of the two comes first; one that
        // involves it, as its first or its second use, is not
        #expect(FileUses.conflict(among: [use("A", x, .write), use("B", x, .read)], involving: "C") == nil)
        #expect(FileUses.conflict(among: [use("A", x, .write), use("B", x, .read)]) != nil)
        #expect(FileUses.conflict(among: [use("C", x, .write), use("B", x, .read)], involving: "C") != nil)
        #expect(FileUses.conflict(among: [use("A", x, .write), use("C", x, .read)], involving: "C") != nil)
        // The input after the output: still the output is the one to move
        let message = FileUses.conflict(among: [use("--report json", x, .write), use("--baseline-report", x, .read)])
        #expect(message?.contains("the run would write over its input; give --report json another path") == true, "\(message ?? "")")
    }

    @Test func theOptionsOfAReportAndOfTheImpactMapAreListed() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = ["run", "--package", ".", "--scheme", "S", "--destination", "platform=macOS"]
        func conflict(_ arguments: [String], workURL: URL? = nil, sources: [String: String] = [:]) throws -> String? {
            let run = try #require(try XCMutate.parseAsRoot(XCMutate.rewrittenArguments(base + arguments)) as? Run)
            return FileUses.conflict(among: try run.fileUses(cwd: directory, rootURL: nil, workURL: workURL, sources: sources))
        }
        let file = directory.appendingPathComponent("file.json").path
        #expect(try conflict(["--select-tests", "impact", "--since", "HEAD", "--impact-map", file, "--report", "markdown:\(file)"])?.contains("--report markdown and --impact-map name the same file") == true)
        // --json-output with --reporter json is no default path: listed without a work directory
        #expect(try conflict(["--reporter", "json", "--json-output", file, "--baseline-report", file])?
            .contains("--json-output and --baseline-report name the same file") == true)
        // Where the config file gave the report
        #expect(try conflict(["--report", "json:\(file)", "--baseline-report", file], sources: ["report": "profile ci"])?
            .contains("--report json (from profile ci) and --baseline-report") == true)
        let work = directory.appendingPathComponent("work")
        let atDefault = work.appendingPathComponent("report/mutation.json").path
        #expect(try conflict(["--reporter", "json", "--baseline-report", atDefault], workURL: work, sources: ["reporter": "profile ci"])?
            .contains("the json report of --reporter json (from profile ci) and --baseline-report") == true)
        // A reporter without a file goes to standard output, and is still one of the outputs
        let outputs = try Run.reportOutputs(reporter: ["text", "json"], report: [], jsonOutput: nil, workURL: work, cwd: directory)
        #expect(outputs.map(\.format) == ["text", "json"] && outputs.first?.path == nil)
        // --json-output takes the json report of --reporter, also next to a json report of --report
        let other = directory.appendingPathComponent("other.json").path
        let withOutput = try Run.reportOutputs(reporter: ["json"], report: ["json:\(other)"], jsonOutput: file, workURL: work, cwd: directory)
        #expect(withOutput.compactMap(\.path?.path) == [file, other])
    }

    /// `merge` lists its inputs and outputs as a run does (#648): the shard reports and the baseline report (also by
    /// its alias, through links), the history, and the reports, also at their default paths under the current directory.
    @Test func mergeListsItsInputsAndOutputs() throws {
        // A directory URL, as the current directory is: relative paths are resolved under it
        let directory = URL(fileURLWithPath: try temporaryDirectory().path, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func path(_ name: String) -> String { directory.appendingPathComponent(name).path }
        try FileManager.default.createDirectory(atPath: path("report"), withIntermediateDirectories: true)
        for name in ["a.json", "b.json", "base.json", "report/mutation.json"] { try Data("{}".utf8).write(to: URL(fileURLWithPath: path(name))) }
        try FileManager.default.createSymbolicLink(atPath: path("link.json"), withDestinationPath: "a.json")
        try FileManager.default.linkItem(atPath: path("a.json"), toPath: path("hard.json"))
        func conflict(_ arguments: [String]) throws -> String? {
            let merge = try #require(try XCMutate.parseAsRoot(["merge"] + arguments) as? Merge)
            do {
                try merge.checkFileUses(cwd: directory)
                return nil
            } catch {
                return XCMutate.message(for: error)
            }
        }
        let overInput = "the merge would write over its input"
        let onlyOne = "only one of them would be left; give one of them another path"
        for (given, pair, kind) in [
            (["a.json", "b.json", "--report", "json:a.json"], "--report json and the shard report a.json", overInput),
            (["a.json", "b.json", "--report", "json:out", "--report", "markdown:out"], "--report json and --report markdown", onlyOne),
            (["a.json", "b.json", "--history", "out.json", "--report", "json:out.json"], "--history and --report json", onlyOne),
            (["a.json", "--baseline", "base.json", "--report", "html:./base.json"], "--report html and --baseline-report", overInput),
            (["a.json", "--baseline-report", "base.json", "--history", "base.json"], "--history and --baseline-report", overInput),
            (["report/mutation.json", "b.json", "--reporter", "json"], "the json report of --reporter json and the shard report report/mutation.json", overInput),
            (["a.json", "b.json", "--history", "link.json"], "--history and the shard report a.json", overInput),
            (["a.json", "b.json", "--report", "sarif:hard.json"], "--report sarif and the shard report a.json", overInput),
            (["link.json", "b.json", "--report", "markdown:\(path("a.json"))"], "--report markdown and the shard report link.json", overInput),
        ] {
            let message = try conflict(given)
            #expect(message?.contains("\(pair) name the same file") == true, "\(given): \(message ?? "")")
            #expect(message?.contains(kind) == true, "\(given): \(message ?? "")")
        }
        #expect(try conflict(["a.json", "b.json", "--report", "json:a.json"])?.contains("give --report json another path") == true)
        // What may be: distinct paths, two reports of one format, standard output, special files, a shard given twice
        // (ShardMerge refuses it), the shards and the baseline report at one file
        for given in [["a.json", "b.json", "--report", "json:out.json", "--report", "markdown:out.md", "--history", "h.jsonl", "--baseline", "base.json", "--reporter", "json"],
                      ["a.json", "b.json", "--report", "json:out.json", "--report", "json:./out.json"],
                      ["a.json", "b.json", "--report", "json:-"],
                      ["a.json", "b.json", "--report", "markdown:/dev/null", "--report", "json:/dev/null", "--history", "/dev/null"],
                      ["a.json", "a.json", "--report", "json:out.json"],
                      ["a.json", "b.json", "--baseline", "link.json"]] {
            #expect(try conflict(given) == nil, "\(given)")
        }
        // An unknown format is still the usage error of the reports
        #expect(try conflict(["a.json", "--report", "pdf:out"])?.contains("Unknown report format: pdf") == true)
    }
}
