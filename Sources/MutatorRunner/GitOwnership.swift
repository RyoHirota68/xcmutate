import Foundation

/// git refuses a repository that belongs to another user than the one who runs it ("detected dubious ownership"),
/// as in a container job whose checkout was made by the runner's user. Every git command then fails as it would
/// outside a repository, so the tool says this cause instead of "not inside a git repository".
public enum GitOwnership {
    /// When git refuses the repository that holds `path` for its owner: the cause and the command that marks the
    /// repository as safe. Nil when git accepts it, when there is no repository, and when git cannot be started.
    public static func refusal(at path: String, environment: [String: String]? = nil) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", path, "rev-parse", "--is-inside-work-tree"]
        // git's messages in English, which is what they are read for
        var environment = environment ?? ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        environment["LANGUAGE"] = nil
        process.environment = environment
        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        do { try process.run() } catch { return nil }
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return nil }
        return refusal(gitError: String(decoding: errorData, as: UTF8.self), path: path)
    }

    /// The message for git's error output, when that output is a refusal for the owner; nil otherwise.
    /// - Parameter path: the directory that was given to git, used when the output names no repository.
    public static func refusal(gitError: String, path: String) -> String? {
        // "detected dubious ownership" since git 2.36; "unsafe repository ('<path>' is owned by someone else)" in 2.35.2
        // to 2.35.x and in the backports of that fix to older versions
        let words: String
        if gitError.contains("dubious ownership") {
            words = "detected dubious ownership"
        } else if gitError.contains("is owned by someone else") {
            words = "unsafe repository"
        } else {
            return nil
        }
        let repository = repositoryPath(in: gitError) ?? path
        return "git refuses the repository at \(repository) because it belongs to another user than the one running xcmutate (\"\(words)\"), which is common in a container job. Mark it as safe and run again: git config --global --add safe.directory \(shellQuoted(repository))"
    }

    /// The path in git's line "detected dubious ownership in repository at '<path>'", or in the older
    /// "unsafe repository ('<path>' is owned by someone else)".
    static func repositoryPath(in gitError: String) -> String? {
        if let marker = gitError.range(of: "unsafe repository ('"),
           let end = gitError[marker.upperBound...].range(of: "' is owned by someone else)"), end.lowerBound > marker.upperBound {
            return String(gitError[marker.upperBound..<end.lowerBound])
        }
        guard let marker = gitError.range(of: "in repository at '") else { return nil }
        // Up to the end of the line, whose last character closes the quote (the path may hold quotes itself). In a
        // String "\r\n" is one Character, equal to neither "\n" nor "\r", so the end of a line is found by isNewline.
        let line = gitError[marker.upperBound...].prefix { !$0.isNewline }
        guard line.count > 1, line.last == "'" else { return nil }
        return String(line.dropLast())
    }

    /// The path as one word of a shell command: in single quotes when it holds anything but plain characters.
    public static func shellQuoted(_ path: String) -> String {
        let plain = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-+@%:,="))
        if !path.isEmpty, path.unicodeScalars.allSatisfy({ plain.contains($0) }) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
