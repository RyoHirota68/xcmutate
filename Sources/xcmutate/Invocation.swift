import ArgumentParser
import Foundation
import MutatorRunner

/// What one invocation of `run` or `plan` was given, kept with the parsed command instead of in the process: a
/// command that parses another one (`plan` checks the run it offers) gives that one its own.
struct Invocation: Sendable, Equatable {
    /// The arguments after the command's name, as typed: before the config file's options were put in front of them.
    var typed: [String] = []
    /// What the parser read: the command, the config file's options, then the typed ones (with `--shared-process auto`
    /// and `off` as their flags).
    var parserArguments: [String] = []
    /// The run options that came from the config file, for the record of the run.
    var expansion = RunProfile.Expansion()
}

/// Holds the `Invocation` of a parsed `run` or `plan`. Not an argument: the parser leaves it empty, and
/// `XCMutate.parse` sets it.
@propertyWrapper
struct InvocationContext: Decodable, Sendable {
    var wrappedValue = Invocation()

    init() {}

    init(from decoder: Decoder) {}
}

extension XCMutate {
    /// Parses `arguments` (the command first) as `main` does: the shared-process forms rewritten, the config file's
    /// run options put in front for `run` and `plan`, and the `Invocation` handed to the parsed command.
    static func parse(_ arguments: [String]) throws -> ParsableCommand {
        let invocation = try prepare(arguments)
        let command = try parseAsRoot(invocation.parserArguments)
        if var run = command as? Run {
            run.invocation = invocation
            // `since: null` in the config file asks for a base: never every file in place of a base that was not
            // given. Checked here, where the config file's options are known (`validate` runs inside the parser,
            // before they are), and before anything is opened, locked or built
            if let message = Run.missingBase(since: run.since, files: run.files, only: run.only, retryUnresolved: run.retryUnresolved, expansion: invocation.expansion) {
                throw ValidationError(message)
            }
            return run
        }
        if var plan = command as? Plan {
            plan.invocation = invocation
            return plan
        }
        return command
    }

    /// `run` and `plan`: the run options of the config file (its `run` object and the profile named by `--profile`) put
    /// in front of the command line's, which therefore win. Only the options before a standalone `--` are read: what
    /// follows it are files, whatever they are named. Other commands, and a request for the help, are left as they are.
    static func prepare(_ arguments: [String]) throws -> Invocation {
        let rewritten = rewrittenArguments(arguments)
        var invocation = Invocation(typed: Array(arguments.dropFirst()), parserArguments: rewritten)
        let options = RunProfile.optionTokens(rewritten)
        // The help is shown whatever the config file holds
        guard let command = arguments.first, command == "run" || command == "plan", !options.contains("--help"), !options.contains("-h") else { return invocation }
        func value(of option: String) -> String? {
            for (index, argument) in options.enumerated() {
                if argument == option, index + 1 < options.count { return options[options.startIndex + index + 1] }
                if argument.hasPrefix(option + "=") { return String(argument.dropFirst(option.count + 1)) }
            }
            return nil
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let root: URL
        if let given = value(of: "--root") {
            root = URL(fileURLWithPath: given, relativeTo: cwd).standardizedFileURL
        } else if let top = try? GitDiff.git(["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines), !top.isEmpty {
            root = URL(fileURLWithPath: top)
        } else {
            root = cwd
        }
        let config = try configFile(given: value(of: "--config"), root: root, cwd: cwd)
        do {
            let expansion = try RunProfile.expand(configAt: config, profile: value(of: "--profile"), given: rewritten)
            // The GitHub Action passes no destination with a profile: platform=macOS when the file has none either
            invocation.expansion = RunProfile.withActionDefaultDestination(expansion, given: rewritten, environment: ProcessInfo.processInfo.environment)
        } catch let failure as RunProfile.Failure {
            throw ValidationError(failure.description)
        }
        invocation.parserArguments = [command] + invocation.expansion.arguments + rewritten.dropFirst()
        return invocation
    }
}
