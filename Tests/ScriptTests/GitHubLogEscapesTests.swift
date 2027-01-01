import Foundation
import Testing

/// The scripts that read the log of a job of GitHub Actions (`gh api repos/…/actions/jobs/<id>/logs`), against a fake
/// `gh`. Such a log holds terminal escape sequences (the colored script of a step). gh 2.102 and later refuse to print
/// it without --allow-escape-sequences and exit 1; an older gh does not know the flag and prints it as it is. Each
/// script must read the same lines with both (#678). scripts/watch-regressions.py is tested the same way in
/// WatchRegressionsTests; scripts/linux-layout-pilot.py reads logs through scripts/ci-timing.py.
@Suite struct GitHubLogEscapesTests {
    static let fakeGH = #"""
    #!/usr/bin/python3
    import os, sys
    ESCAPES = "--allow-escape-sequences"
    args = sys.argv[1:]
    with open(os.environ["FAKE_GH_LOG"], "a") as log:
        log.write(" ".join(args) + "\n")
    new = os.environ["FAKE_GH_KIND"] == "new"
    if ESCAPES in args and not new:
        print(f"unknown flag: {ESCAPES}\n\nUsage:  gh api <endpoint> [flags]", file=sys.stderr); sys.exit(1)
    if args[0] == "api" and args[-1].endswith("/logs"):
        if ESCAPES not in args and new:
            print(f"the response contains terminal escape sequences; pass {ESCAPES} to output it anyway", file=sys.stderr)
            sys.exit(1)
        sys.stdout.write("\ufeff2026-12-01T00:00:00.0000000Z \x1b[36;1mgit log -1 --format='checking %H %s'\x1b[0m\n"
                         "2026-12-01T00:00:01.0000000Z checking 0123456789abcdef0123456789abcdef01234567 the change\n"
                         "2026-12-01T00:00:02.0000000Z run-checks: fixture-one-process: passed in 12 s\n"
                         "2026-12-01T00:00:03.0000000Z portable-unit-tests: listed 10, ran 9, skipped 1 of 10\n")
        sys.exit(0)
    print("fake gh: unexpected " + " ".join(args), file=sys.stderr); sys.exit(1)
    """#

    /// Calls the function of each script that reads a job's log, and prints what each read as one line of JSON.
    static let reader = #"""
    import importlib.util, json, os, sys
    root, repo = sys.argv[1], "owner/repo"
    def load(name):
        spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(root, "scripts", name + ".py"))
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    ct, rr, rm, lp = (load(n) for n in ("ci-timing", "release-readiness", "regression-minutes", "linux-layout-pilot"))
    gh = os.environ["FAKE_GH"]
    out = {"ci-timing": ct.log_of(ct.Source(repo, gh=gh), {"id": 1})}
    os.environ["RELEASE_READINESS_GH"] = gh
    out["release-readiness"] = rr.log_of(rr.Source(repo), 2)
    out["regression-minutes"] = rm.log_lines(3)        # runs the gh on PATH
    out["linux-layout-pilot"] = lp.coverage_of(ct.Source(repo, gh=gh), {"id": 4})
    print(json.dumps(out, sort_keys=True))
    """#

    static func read(_ kind: String) throws -> (output: [String: Any], calls: [String]) {
        try withTemporaryDirectory { directory in
            let bin = directory.appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let gh = bin.appendingPathComponent("gh")
            try writeExecutable(fakeGH, to: gh)
            let reader = directory.appendingPathComponent("reader.py")
            try Self.reader.write(to: reader, atomically: true, encoding: .utf8)
            let log = directory.appendingPathComponent("calls.log")
            let result = try #require(runProcess("/usr/bin/python3", ["-I", reader.path, repositoryRoot.path], environment: [
                "FAKE_GH": gh.path, "FAKE_GH_KIND": kind, "FAKE_GH_LOG": log.path, "XCMUTATE_REPO": "owner/repo",
                "PATH": "\(bin.path):/usr/bin:/bin",
            ]))
            #expect(result.status == 0, "\(result.output)")
            let line = result.output.split(separator: "\n").last.map(String.init) ?? ""
            let output = try #require(try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                                      "\(result.output)")
            let calls = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            return (output, calls)
        }
    }

    @Test func eachScriptReadsALogWithEscapeSequencesWithANewAndAnOldGh() throws {
        let new = try Self.read("new")
        let old = try Self.read("old")
        #expect(NSDictionary(dictionary: new.output).isEqual(to: old.output), "\(new.output) \(old.output)")
        let checking = "2026-12-01T00:00:01.0000000Z checking 0123456789abcdef0123456789abcdef01234567 the change"
        #expect((new.output["ci-timing"] as? [String]) == [checking, "2026-12-01T00:00:02.0000000Z run-checks: fixture-one-process: passed in 12 s"],
                "\(new.output)")
        #expect((new.output["release-readiness"] as? String)?.contains(checking) == true, "\(new.output)")
        // The text is as gh printed it, escape sequences included, as an older gh did: nothing a pattern reads changes
        let lines = try #require(new.output["regression-minutes"] as? [String])
        #expect(lines.first?.hasSuffix("2026-12-01T00:00:00.0000000Z \u{1b}[36;1mgit log -1 --format='checking %H %s'\u{1b}[0m")
                == true, "\(lines)")
        #expect(lines.contains("checking 0123456789abcdef0123456789abcdef01234567 the change"), "\(lines)")
        // None (JSON null) when the log cannot be read
        #expect(new.output["linux-layout-pilot"] is [String: Any], "\(new.output)")
        // A new gh is given the flag for every log; an older gh is asked with it once per script (the reader makes four
        // sources), and again without it
        #expect(new.calls.count == 4 && new.calls.allSatisfy { $0.contains("--allow-escape-sequences") }, "\(new.calls)")
        #expect(old.calls.count == 8 && old.calls.filter { $0.contains("--allow-escape-sequences") }.count == 4, "\(old.calls)")
    }
}
