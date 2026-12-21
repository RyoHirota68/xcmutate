import Foundation
@testable import MutatorRunner
import Testing

/// The cause that the tool gives when git refuses a repository for its owner.
@Suite("A repository that git refuses for its owner")
struct GitOwnershipTests {
    /// git takes every repository as owned by someone else with this variable (one of its own test switches).
    static func refusingEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TEST_ASSUME_DIFFERENT_OWNER"] = "1"
        return environment
    }

    static func makeRepository(in directory: URL) throws -> URL {
        let repository = directory.appendingPathComponent("a repo")
        try FileManager.default.createDirectory(at: repository.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "init", "-q", repository.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return repository
    }

    @Test func aRefusedRepositoryIsNamedWithTheCommandThatMarksItSafe() throws {
        try withTemporaryDirectory { directory in
            let repository = try Self.makeRepository(in: directory)
            // From a directory inside it, git names the top of the repository
            let inside = repository.appendingPathComponent("Sources").path
            let message = try #require(GitOwnership.refusal(at: inside, environment: Self.refusingEnvironment()))
            #expect(message.contains("dubious ownership"))
            #expect(message.contains("git config --global --add safe.directory '"))
            #expect(!message.contains("not inside a git repository"))
            // The path in the command is the one git names, the top of the repository, quoted for its space
            #expect(message.hasSuffix("/a repo'"))
            #expect(!message.contains("Sources"))
        }
    }

    @Test func anAcceptedRepositoryOrNoRepositoryIsNoRefusal() throws {
        try withTemporaryDirectory { directory in
            let repository = try Self.makeRepository(in: directory)
            #expect(GitOwnership.refusal(at: repository.path) == nil)
            // Outside a repository git fails for another reason, which stays "not inside a git repository"
            let outside = directory.appendingPathComponent("plain")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            var environment = Self.refusingEnvironment()
            environment["GIT_CEILING_DIRECTORIES"] = directory.path
            #expect(GitOwnership.refusal(at: outside.path, environment: environment) == nil)
        }
    }

    @Test func gitsOutputIsReadForThePathOfTheRepository() {
        let output = """
        fatal: detected dubious ownership in repository at '/__w/pkg/it's here'
        To add an exception for this directory, call:

        \tgit config --global --add safe.directory '/__w/pkg/it'\\''s here'
        """
        let message = GitOwnership.refusal(gitError: output, path: "/__w/pkg/it's here/Sources")
        #expect(message?.contains("git refuses the repository at /__w/pkg/it's here because") == true)
        #expect(message?.hasSuffix("safe.directory '/__w/pkg/it'\\''s here'") == true)
        // Without the path in git's output, the directory given is the one named
        let short = GitOwnership.refusal(gitError: "fatal: detected dubious ownership in repository", path: "/__w/pkg/pkg")
        #expect(short?.hasSuffix("safe.directory /__w/pkg/pkg") == true)
        // The words of git 2.35.2 to 2.35.x and of the backports of that fix
        let older = GitOwnership.refusal(gitError: "fatal: unsafe repository ('/__w/pkg/pkg' is owned by someone else)\nTo add an exception for this directory, call:", path: "/__w/pkg/pkg/Sources")
        #expect(older?.contains("at /__w/pkg/pkg because") == true)
        #expect(older?.contains("(\"unsafe repository\")") == true)
        #expect(older?.hasSuffix("safe.directory /__w/pkg/pkg") == true)
        #expect(GitOwnership.refusal(gitError: "fatal: not a git repository (or any of the parent directories): .git", path: "/x") == nil)
    }

    @Test func plainPathsAreNotQuoted() {
        #expect(GitOwnership.shellQuoted("/__w/hummingbird/hummingbird") == "/__w/hummingbird/hummingbird")
        #expect(GitOwnership.shellQuoted("/a b") == "'/a b'")
        #expect(GitOwnership.shellQuoted("/a$b") == "'/a$b'")
        #expect(GitOwnership.shellQuoted("") == "''")
    }
}
