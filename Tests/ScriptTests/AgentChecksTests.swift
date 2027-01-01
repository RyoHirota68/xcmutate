import Foundation
import Testing

/// The checks that do not rely on an agent remembering a step: scripts/git-hooks/pre-push outside a push (--range for
/// CI, --worktree for uncommitted work), scripts/agent-stop-check.sh (the Claude Code Stop hook of
/// .claude/settings.json) and scripts/changed-gates.py (the files that decide whether a change passes). Each runs in
/// a repository of its own, made from a copy of the files that the scripts read.
@Suite struct AgentChecksTests {
    /// The files that the scripts read; committed as the base, which is also origin/main.
    static let copied = [
        "scripts/agent-stop-check.sh", "scripts/changed-gates.py", "scripts/git-hooks/pre-push",
        "scripts/git-hooks/pre-push.allow", "scripts/generate-agent-guide.py", "scripts/checks-for-change.py",
        "scripts/collect-changelog.py", "CONTRIBUTING.md", "CHANGELOG.md", "changelog.d/README.md",
        "docs/agent-guide.md", "docs/agent-tasks.md", ".claude/skills/mutation-test-loop/SKILL.md",
        "Sources/MutatorRunner/AgentGuideText.swift", "Sources/MutatorRunner/AgentSkillText.swift",
        "Sources/MutatorRunner/AgentTaskText.swift",
    ]

    /// The hook of this checkout, as the session's project runs it; the worktrees it checks are the scratch ones.
    static let hook = repositoryRoot.appendingPathComponent("scripts/agent-stop-check.sh").path

    struct Repository {
        let root = Scratch.unique("agent-checks")
        let terms: URL
        var summary: URL { root.appendingPathExtension("summary.md") }

        init() throws {
            let fm = FileManager.default
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            terms = root.appendingPathExtension("terms")
            try "made-up-private-name\n".write(to: terms, atomically: true, encoding: .utf8)
            for path in AgentChecksTests.copied {
                let target = root.appendingPathComponent(path)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try copyExecutable(from: repositoryRoot.appendingPathComponent(path), to: target)   // some are run from here (#549)
            }
            try write("Tests/SomeTests.swift", "@Test func one() {\n    #expect(1 == 1)\n}\n")
            try write("Fixtures/Some/expected.json", "{}\n")
            try write("Sources/Some.swift", "let some = 1\n")
            try sh("git init -q -b main . && git add -A && git commit -q -m Base && git update-ref refs/remotes/origin/main HEAD")
        }

        func write(_ path: String, _ text: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }

        /// A shell command in the repository, with git configured only here.
        @discardableResult
        func sh(_ command: String) throws -> (status: Int32, output: String) {
            try #require(runProcess("/bin/bash", ["-c", "cd \"$1\" && \(command)", "bash", root.path], environment: [
                "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_AUTHOR_NAME": "Someone", "GIT_AUTHOR_EMAIL": "someone@example.invalid",
                "GIT_COMMITTER_NAME": "Someone", "GIT_COMMITTER_EMAIL": "someone@example.invalid",
                "XCMUTATE_PRIVATE_TERMS": terms.path, "CLAUDE_PROJECT_DIR": root.path,
                "GITHUB_STEP_SUMMARY": summary.path,   // not the summary of the CI job that runs the tests
            ]))
        }

        func commit(_ message: String) throws { try sh("git add -A && git commit -q -m '\(message)'") }

        /// The Stop hook as Claude Code runs it: its JSON on standard input, with a transcript in which the session
        /// edited the files named in `edited` (paths in the repository, or absolute paths), or in which a subagent of
        /// the session edited them. The hook's cwd is elsewhere: what it checks follows from the edits.
        func stopHook(session: String = "session-a", edited: [String] = ["Sources/Some.swift"], bySubagent: Bool = false)
            throws -> (status: Int32, output: String)
        {
            let top = try #require(sh("git rev-parse --show-toplevel").output.split(separator: "\n").first.map(String.init))
            let transcript = root.appendingPathExtension("\(session).jsonl")
            let subagents = root.appendingPathExtension(session).appendingPathComponent("subagents")
            var lines = [#"{"type":"user","message":{"role":"user","content":"Look at it"}}"#]
            for path in edited {
                let file = path.hasPrefix("/") ? path : "\(top)/\(path)"
                lines.append(#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Edit","input":{"file_path":"\#(file)"}}]}}"#)
            }
            let text = lines.joined(separator: "\n") + "\n"
            if bySubagent {
                try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
                try text.write(to: subagents.appendingPathComponent("agent-1.jsonl"), atomically: true, encoding: .utf8)
                try lines[0].write(to: transcript, atomically: true, encoding: .utf8)
            } else {
                try text.write(to: transcript, atomically: true, encoding: .utf8)
            }
            defer {
                try? FileManager.default.removeItem(at: transcript)
                try? FileManager.default.removeItem(at: subagents.deletingLastPathComponent())
            }
            return try sh("cd / && printf '{\"cwd\":\"/\",\"session_id\":\"\(session)\",\"transcript_path\":\"%s\"}' '\(transcript.path)'"
                + " | '\(AgentChecksTests.hook)' --hook")
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: terms)
            try? FileManager.default.removeItem(at: summary)
        }
    }

    /// CI's form: the commits of a range, wherever the hook is not installed.
    @Test func theRangeOfAPullRequestIsSearched() throws {
        let repo = try Repository()
        defer { repo.remove() }
        try repo.write("notes.md", "Nothing to see.\n")
        try repo.commit("Add notes")
        let clean = try repo.sh("scripts/git-hooks/pre-push --range origin/main HEAD")
        #expect(clean.status == 0, "\(clean.output)")
        #expect(clean.output.contains("1 commit(s) checked"), "\(clean.output)")

        try repo.write("notes.md", "Built in /Users/someone/project.\n")
        try repo.commit("Say where")
        try repo.write("more.md", "For made-up-private-name.\n")
        try repo.commit("Name it")
        let found = try repo.sh("scripts/git-hooks/pre-push --range origin/main HEAD")
        #expect(found.status == 1, "\(found.output)")
        #expect(found.output.contains("path or address: notes.md:1:"), "\(found.output)")
        #expect(found.output.contains("private term: more.md:1:"), "\(found.output)")
        #expect(found.output.contains("the commits of origin/main..HEAD have matches"), "\(found.output)")

        #expect(try repo.sh("scripts/git-hooks/pre-push --range origin/main").status == 2)
    }

    /// Before a commit: tracked changes and untracked files are searched, and commit messages since origin/main.
    @Test func theWorkingTreeIsSearchedBeforeACommit() throws {
        let repo = try Repository()
        defer { repo.remove() }
        let nothing = try repo.sh("scripts/git-hooks/pre-push --worktree")
        #expect(nothing.status == 0, "\(nothing.output)")

        try repo.write("Sources/Some.swift", "let some = 1 // made-up-private-name\n")
        let tracked = try repo.sh("scripts/git-hooks/pre-push --worktree")
        #expect(tracked.status == 1, "\(tracked.output)")
        #expect(tracked.output.contains("private term: Sources/Some.swift:1:"), "\(tracked.output)")

        try repo.sh("git checkout -q Sources/Some.swift")
        try repo.write("new.txt", "first\nmail someone@company.co.jp\n")
        let untracked = try repo.sh("scripts/git-hooks/pre-push --worktree")
        #expect(untracked.status == 1, "\(untracked.output)")
        #expect(untracked.output.contains("path or address: new.txt:2:"), "\(untracked.output)")

        try repo.write("new.txt", "first\n")

        // Names that grep and awk could take for an option or an assignment, a link, and diff.noprefix
        for name in ["-dash.txt", "env=local.txt"] {
            try repo.write(name, "see /Users/someone/x\n")
            let odd = try repo.sh("git -c diff.noprefix=true status >/dev/null; scripts/git-hooks/pre-push --worktree </dev/null")
            #expect(odd.status == 1, "\(odd.output)")
            #expect(odd.output.contains("path or address: \(name):1:"), "\(odd.output)")
            try FileManager.default.removeItem(at: repo.root.appendingPathComponent(name))
        }
        try repo.write("../outside-\(repo.root.lastPathComponent).txt", "see /Users/someone/x\n")
        try repo.sh("ln -s ../outside-\(repo.root.lastPathComponent).txt link.txt")
        let link = try repo.sh("scripts/git-hooks/pre-push --worktree")
        #expect(!link.output.contains("path or address: link.txt"), "\(link.output)")   // the target's text is not read
        try repo.sh("rm link.txt ../outside-\(repo.root.lastPathComponent).txt")
        try repo.write("Sources/Some.swift", "let some = 1 // /Users/someone\n")
        let noprefix = try repo.sh("git config diff.noprefix true && scripts/git-hooks/pre-push --worktree; s=$?; git config --unset diff.noprefix; exit $s")
        #expect(noprefix.output.contains("path or address: Sources/Some.swift:1:"), "\(noprefix.output)")
        try repo.sh("git checkout -q Sources/Some.swift")

        try repo.write("notes.md", "Built in /Users/someone/project.\n")
        try repo.commit("Say where")
        try repo.write("notes.md", "Built here.\n")
        let history = try repo.sh("scripts/git-hooks/pre-push --worktree")
        #expect(history.status == 1, "\(history.output)")
        #expect(history.output.contains("path or address: notes.md:1:"), "\(history.output)")

        try repo.commit("Remove it")
        try repo.sh("git update-ref refs/remotes/origin/main HEAD")
        try repo.sh("git add -A && git commit -q --allow-empty -m 'Fix it for made-up-private-name'")
        let message = try repo.sh("scripts/git-hooks/pre-push --worktree")
        #expect(message.status == 1, "\(message.output)")
        #expect(message.output.contains("private term: commit "), "\(message.output)")
    }

    /// The same problems block at most twice; a log that grows keeps its problems, a new file with a match is new.
    @Test func theStopHookBlocksAtMostTwiceForTheSameProblems() throws {
        let repo = try Repository()
        defer { repo.remove() }
        let unchanged = try repo.stopHook()
        #expect(unchanged.status == 0 && unchanged.output.isEmpty, "\(unchanged.output)")

        try repo.write("Sources/Some.swift", "let some = 2\n")
        #expect(try repo.stopHook().status == 0)

        try repo.write("check.log", "see /Users/someone/x\n")
        let first = try repo.stopHook()
        #expect(first.status == 2, "\(first.output)")
        #expect(first.output.contains("path or address: check.log:1:"), "\(first.output)")
        #expect(first.output.contains("failed: private names, paths and secrets"), "\(first.output)")
        try repo.write("check.log", "see /Users/someone/x\nand /Users/someone/y\n")
        #expect(try repo.stopHook().status == 2)
        let third = try repo.stopHook()
        #expect(third.status == 0, "\(third.output)")
        #expect(third.output.contains(#"{"systemMessage": "agent-stop-check: "#), "\(third.output)")
        #expect(third.output.contains("not blocking again"), "\(third.output)")
        #expect(try repo.stopHook(session: "session-b").status == 2)

        try repo.write("other.txt", "see /Users/someone/z\n")
        #expect(try repo.stopHook().status == 2)

        // Fixed, then back later in the session: it blocks again
        for name in ["check.log", "other.txt"] {
            try FileManager.default.removeItem(at: repo.root.appendingPathComponent(name))
        }
        #expect(try repo.stopHook().status == 0)
        try repo.write("check.log", "see /Users/someone/x\n")
        #expect(try repo.stopHook().status == 2)

        // A line that is not valid UTF-8 (Latin-1) is found and reported, not lost to a decoding error
        try Data("caf".utf8 + [0xE9] + " in /Users/someone/x\n".utf8).write(to: repo.root.appendingPathComponent("latin1.txt"))
        // A module of the worktree's top is not imported by the hook's own Python
        try repo.write("re.py", "open('ran-re', 'w').close()\n")
        let latin1 = try repo.stopHook(session: "session-latin1")
        #expect(latin1.status == 2, "\(latin1.output)")
        #expect(latin1.output.contains("path or address: latin1.txt:1:"), "\(latin1.output)")
        #expect(!latin1.output.contains("Traceback"), "\(latin1.output)")
        #expect(!FileManager.default.fileExists(atPath: repo.root.appendingPathComponent("ran-re").path))
        try FileManager.default.removeItem(at: repo.root.appendingPathComponent("re.py"))
        try FileManager.default.removeItem(at: repo.root.appendingPathComponent("latin1.txt"))

        let many = (1...100).map { "/Users/someone/\($0)" }.joined(separator: "\n")
        try repo.write("many.txt", many + "\n")
        let long = try repo.stopHook()
        #expect(long.status == 2)
        #expect(long.output.contains("lines in all"), "\(long.output)")
        #expect(long.output.split(separator: "\n").count < 50, "\(long.output)")
    }

    /// The other checks run for what the branch changed: a stale generated text that the branch made stops it, one
    /// that is already on origin/main does not.
    @Test func theStopHookChecksGeneratedTextsOnlyWhenTheBranchChangedThem() throws {
        let repo = try Repository()
        defer { repo.remove() }
        try repo.write("docs/agent-guide.md", "A changed guide.\n")
        let stale = try repo.stopHook(edited: ["docs/agent-guide.md"])
        #expect(stale.status == 2, "\(stale.output)")
        #expect(stale.output.contains("failed: generated texts are out of date"), "\(stale.output)")

        try repo.commit("Leave it stale on main")
        try repo.sh("git update-ref refs/remotes/origin/main HEAD")
        try repo.write("Sources/Some.swift", "let some = 2\n")
        let other = try repo.stopHook()
        #expect(other.status == 0, "\(other.output)")
    }

    /// A session that edited nothing in this worktree (it only read, or it works in another worktree) is not stopped
    /// for what another session left there. Run by hand, from a pipe or a terminal, it checks.
    @Test func theStopHookLeavesASessionThatDidNotEditHereAlone() throws {
        let repo = try Repository()
        defer { repo.remove() }
        try repo.write("leak.txt", "see /Users/someone/x\n")
        let reader = try repo.stopHook(session: "reader", edited: [])
        #expect(reader.status == 0 && reader.output.isEmpty, "\(reader.output)")
        let elsewhere = try repo.stopHook(session: "elsewhere", edited: [repo.root.path + "-other/Sources/Some.swift"])
        #expect(elsewhere.status == 0 && elsewhere.output.isEmpty, "\(elsewhere.output)")
        // A worktree that the session made inside this one and removed again: not this one's changes
        let removed = try repo.stopHook(session: "removed", edited: [".claude/worktrees/gone/Sources/Some.swift"])
        #expect(removed.status == 0 && removed.output.isEmpty, "\(removed.output)")
        #expect(try repo.stopHook(session: "writer").status == 2)
        #expect(try repo.stopHook(session: "coordinator", bySubagent: true).status == 2)
        for _ in 1...3 {
            let byHand = try repo.sh("scripts/agent-stop-check.sh </dev/null")
            #expect(byHand.status == 2, "\(byHand.output)")
        }
    }

    /// Run by hand from a shell whose standard input is a pipe that never closes, as an agent's often is, it returns
    /// and checks the worktree of the current directory (#685). Without --hook, the hook's JSON that ends in time is
    /// still read: a session that started before the hook passed --hook runs the command it started with.
    @Test func theStopHookRunByHandReturnsWhenStandardInputDoesNotClose() throws {
        let repo = try Repository()
        defer { repo.remove() }
        try repo.write("leak.txt", "see /Users/someone/x\n")
        // A writer that holds the pipe open without writing; after 30 seconds a guard ends it, so that a run that
        // reads standard input ends too, late, instead of never
        let open = try repo.sh(#"""
            fifo="$(mktemp -u "${TMPDIR:-/tmp}/agent-stop-check-fifo.XXXXXX")" && mkfifo "$fifo" || exit 90
            sleep 60 >"$fifo" 2>/dev/null & writer=$!
            ( sleep 30; kill "$writer" 2>/dev/null ) >/dev/null 2>&1 & guard=$!
            start=$(date +%s)
            scripts/agent-stop-check.sh <"$fifo"; status=$?
            echo "seconds: $(( $(date +%s) - start ))"
            kill "$writer" "$guard" 2>/dev/null; rm -f "$fifo"
            exit "$status"
            """#)
        #expect(open.status == 2, "\(open.output)")
        #expect(open.output.contains("path or address: leak.txt:1:"), "\(open.output)")
        let seconds = try #require(open.output.split(separator: "\n").last { $0.hasPrefix("seconds: ") }.flatMap { Int($0.dropFirst(9)) })
        #expect(seconds < 20, "\(open.output)")
        // The hook's JSON without --hook: a session that edited nothing here is not stopped, as with --hook
        let piped = try repo.sh(#"printf '{"session_id":"reader","transcript_path":"/nonexistent.jsonl"}' | scripts/agent-stop-check.sh"#)
        #expect(piped.status == 0 && piped.output.isEmpty, "\(piped.output)")
        #expect(try repo.sh("scripts/agent-stop-check.sh </dev/null").status == 2)
        // Only a blank line is no input: the current directory is checked
        #expect(try repo.sh("echo | scripts/agent-stop-check.sh").status == 2)
    }

    /// What the search for secrets matched is not repeated to the agent, only where it is.
    @Test func theStopHookLeavesTheTextOfSecretsOut() throws {
        let repo = try Repository()
        defer { repo.remove() }
        try repo.write("local.env", "SERVICE_API_KEY=made-up-value-123\nurl=https://x:password-made-up-value-456@host.com/x\nsee /Users/someone/x\n")
        let result = try repo.stopHook()
        #expect(result.status == 2, "\(result.output)")
        #expect(result.output.contains("secret: local.env:1: (text left out)"), "\(result.output)")
        #expect(result.output.contains("path or address: local.env:2: (text left out)"), "\(result.output)")
        #expect(result.output.contains("path or address: local.env:3:see /Users/someone/x"), "\(result.output)")
        #expect(!result.output.contains("made-up-value"), "\(result.output)")

        // Expected by the allow list as a secret (SECURITY.md), but found by another search: still left out
        try FileManager.default.removeItem(at: repo.root.appendingPathComponent("local.env"))
        try repo.write("SECURITY.md", "password made-up-value-789 from me@corp.com\n")
        let allowed = try repo.stopHook(session: "session-b")
        #expect(allowed.status == 2, "\(allowed.output)")
        #expect(allowed.output.contains("path or address: SECURITY.md:1: (text left out)"), "\(allowed.output)")
        #expect(!allowed.output.contains("made-up-value"), "\(allowed.output)")

        // A place in the text of the line does not change the place that is left out
        try repo.write("SECURITY.md", "nothing\n")
        try repo.write("other.env", "password made-up-value-321 # rotated 10:30:00\n")
        let colons = try repo.stopHook(session: "session-c")
        #expect(colons.status == 2, "\(colons.output)")
        #expect(colons.output.contains("secret: other.env:1: (text left out)"), "\(colons.output)")
        #expect(!colons.output.contains("made-up-value"), "\(colons.output)")

        // A line that ends with a carriage return only: still one place, left out
        try FileManager.default.removeItem(at: repo.root.appendingPathComponent("other.env"))
        try repo.write("old.cfg", "x=1\rpassword made-up-value-654\r")
        let returns = try repo.stopHook(session: "session-d")
        #expect(returns.status == 2, "\(returns.output)")
        #expect(!returns.output.contains("made-up-value"), "\(returns.output)")
    }

    /// A message is searched for what looks like a value, not for words such as "password".
    @Test func commitMessagesAreSearchedForValues() throws {
        let repo = try Repository()
        defer { repo.remove() }
        try repo.write("notes.md", "Notes.\n")
        try repo.commit("Say where the password comes from")
        let words = try repo.sh("scripts/git-hooks/pre-push --range origin/main HEAD")
        #expect(words.status == 0, "\(words.output)")
        try repo.write("notes.md", "More notes.\n")
        try repo.commit("Use " + "ghp_" + String(repeating: "A", count: 24))
        let value = try repo.sh("scripts/git-hooks/pre-push --range origin/main HEAD")
        #expect(value.status == 1, "\(value.output)")
        #expect(value.output.contains("secret: commit "), "\(value.output)")
    }

    /// Commits that add something and take it out again are still sent by a push: a tree equal to origin/main with
    /// commits on top is checked.
    @Test func theStopHookChecksCommitsThatCancelOut() throws {
        let repo = try Repository()
        defer { repo.remove() }
        try repo.write("notes.md", "Built in /Users/someone/project.\n")
        try repo.commit("Say where")
        try FileManager.default.removeItem(at: repo.root.appendingPathComponent("notes.md"))
        try repo.commit("Take it out")
        let result = try repo.stopHook(edited: ["notes.md"])
        #expect(result.status == 2, "\(result.output)")
        #expect(result.output.contains("path or address: notes.md:1:"), "\(result.output)")

        // The same in a directory that the branch removed again: the edits were all in it
        try repo.write("Sources/Foo/Bar.swift", "// /Users/someone/bar\n")
        try repo.commit("Add bar")
        try repo.sh("git rm -q -r Sources/Foo && git commit -q -m 'Remove bar'")
        let nested = try repo.stopHook(session: "session-nested", edited: ["Sources/Foo/Bar.swift"])
        #expect(nested.status == 2, "\(nested.output)")
        #expect(nested.output.contains("path or address: Sources/Foo/Bar.swift:1:"), "\(nested.output)")
    }

    /// A worktree whose scripts differ from origin/main and from the hook's own copies (a branch that someone else
    /// wrote) does not run them; a file name that the places cannot be read from still has its text left out.
    @Test func theStopHookRunsOnlyScriptsItKnowsAndHidesUnreadablePlaces() throws {
        let repo = try Repository()
        defer { repo.remove() }
        try repo.write("scripts/git-hooks/pre-push", "#!/bin/bash\n# --worktree)\ntouch ran\nexit 1\n")
        try repo.write("leak.txt", "see /Users/someone/x\n")
        let foreign = try repo.stopHook()
        #expect(foreign.status == 0, "\(foreign.output)")
        #expect(foreign.output.contains("not run, the branch changed it: scripts/git-hooks/pre-push"), "\(foreign.output)")
        #expect(!FileManager.default.fileExists(atPath: repo.root.appendingPathComponent("ran").path))

        try repo.sh("git checkout -q scripts/git-hooks/pre-push && rm leak.txt")
        try repo.write("a:b.env", "password made-up-value-987\n")
        let unreadable = try repo.stopHook()
        #expect(unreadable.status == 2, "\(unreadable.output)")
        #expect(unreadable.output.contains("(a place that cannot be read; text left out)"), "\(unreadable.output)")
        #expect(!unreadable.output.contains("made-up-value"), "\(unreadable.output)")
    }

    /// A branch from before --worktree: its pre-push hook would take the option for a remote and find nothing.
    @Test func theStopHookSkipsABranchWhosePrePushHookIsOlder() throws {
        let repo = try Repository()
        defer { repo.remove() }
        try repo.write("scripts/git-hooks/pre-push", "#!/bin/bash\nexit 0\n")
        try repo.write("leak.txt", "see /Users/someone/x\n")
        let result = try repo.stopHook()
        #expect(result.status == 0 && result.output.isEmpty, "\(result.output)")
    }

    @Test func changedGatesNamesExpectationsChecksAndRemovedAssertions() throws {
        let repo = try Repository()
        defer { repo.remove() }
        try repo.write("Sources/Some.swift", "let some = 2\n")
        try repo.write("Tests/SomeTests.swift", "@Test func one() {\n    #expect(1 == 1)\n}\n\n@Test func two() {}\n")
        try repo.commit("Only code and a new test")
        let none = try repo.sh("scripts/changed-gates.py")
        #expect(none.status == 0, "\(none.output)")
        #expect(none.output.contains("no file that decides whether a change passes was changed"), "\(none.output)")

        try repo.write("Fixtures/Some/expected.json", "{\"killed\": 1}\n")
        try repo.write("Tests/SomeTests.swift", "@Test func one() {}\n")
        try repo.write("scripts/verify-something.sh", "true\n")
        try repo.write("Tests/OtherTests.swift", "@Suite(.disabled()) struct Other {}\n")
        try repo.write("Fixtures/Some/Package.swift", "// tools\n")
        try repo.commit("Loosen")
        let found = try repo.sh("scripts/changed-gates.py --github")
        #expect(found.status == 0, "\(found.output)")
        #expect(found.output.contains("expectations  Fixtures/Some/expected.json"), "\(found.output)")
        #expect(found.output.contains("checks        scripts/verify-something.sh"), "\(found.output)")
        #expect(found.output.contains("assertions    Tests/SomeTests.swift (2 line(s)"), "\(found.output)")
        #expect(found.output.contains("assertions    Tests/OtherTests.swift (1 line(s) that disable or skip tests added)"),
                "\(found.output)")
        #expect(found.output.contains("::warning title=Files that decide whether a change passes::5 changed"),
                "\(found.output)")
        let summary = try String(contentsOf: repo.summary, encoding: .utf8)
        #expect(summary.contains("| expectations | `Fixtures/Some/expected.json` |"), "\(summary)")
    }
}
