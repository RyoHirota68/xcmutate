import Foundation
import Testing

/// docs/recipes.md names options and links to sections of the other documents. These tests check that every option
/// it names is an option of the command it belongs to, and that the links of every Markdown file point at a file and
/// a heading that exist.
@Suite struct DocumentationLinkTests {
    /// Every Markdown file of the repository. The agent guide is compiled into the executable, so its links are full
    /// URLs of this repository, which are checked as paths in it.
    ///
    /// In a clone, the files that git knows, as a run's work copy takes them. A run of xcmutate on its own source
    /// (scripts/self-mutation.sh) tests a copy of the files under the clone's `.build`, which has no `.git` and which the
    /// clone ignores, so there the copy's directories are walked instead.
    static func pages(in root: URL = repositoryRoot) throws -> [String] {
        guard try gitKnows(root) else { return walkedPages(in: root) }
        // The files that a run's work copy holds: those tracked and those untracked that are not ignored, without
        // those deleted but still in git's index
        return try gitFiles(in: root, "*.md")
            .filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
    }

    struct GitFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// Whether `root` is in a git work tree that does not ignore it. False without git, outside any work tree, and in a
    /// directory that the work tree around it ignores (a run's work copy under the clone's `.build`); any other error
    /// of git is thrown, so that a clone where git fails is not quietly walked.
    static func gitKnows(_ root: URL) throws -> Bool {
        // In English, to recognize the message
        let english = ["LC_ALL": "C"]
        guard let top = runProcess("/usr/bin/git", ["-C", root.path, "rev-parse", "--show-toplevel"], environment: english)
        else { return false }
        if top.status != 0 {
            if top.output.contains("not a git repository") { return false }
            throw GitFailure(description: "git rev-parse --show-toplevel: \(top.output)")
        }
        let ignored = try #require(runProcess("/usr/bin/git", ["-C", root.path, "check-ignore", "-q", "."]))
        switch ignored.status {
        case 0: return false
        case 1: return true
        default: throw GitFailure(description: "git check-ignore: \(ignored.output)")
        }
    }

    /// `git ls-files -co --exclude-standard` in `root`: the paths, relative to it, of the files tracked and of those
    /// untracked that are not ignored. NUL-separated, so that names with other than ASCII letters are not quoted.
    static func gitFiles(in root: URL, _ pathspecs: String...) throws -> [String] {
        let arguments = ["-C", root.path, "ls-files", "-z", "-co", "--exclude-standard", "--"] + pathspecs
        let listed = try #require(runProcess("/usr/bin/git", arguments))
        try #require(listed.status == 0, "git ls-files: \(listed.output)")
        return listed.output.split(separator: "\0").map(String.init)
    }

    /// Directories that hold build products and tools' state, not pages: those that `.gitignore` names.
    static let skippedDirectories: Set<String> = [".git", ".build", ".swiftpm", "DerivedData", "xcuserdata"]

    /// The `*.md` files under `root`, as paths relative to it, outside `skippedDirectories`. A link is listed under its
    /// own name, as git lists it, and the directories it points at are not entered.
    static func walkedPages(in root: URL) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var pages: [String] = []
        while let path = walker.nextObject() as? String {
            if walker.fileAttributes?[.type] as? FileAttributeType == .typeDirectory {
                if skippedDirectories.contains((path as NSString).lastPathComponent) { walker.skipDescendants() }
                continue
            }
            if (path as NSString).pathExtension == "md" { pages.append(path) }
        }
        return pages.sorted()
    }

    /// A copy of the files that git knows, made the way a run's work copy is made (`git ls-files -co
    /// --exclude-standard`), has the same pages when its directories are walked, also with build products beside them.
    @Test(.enabled(if: (try? DocumentationLinkTests.gitKnows(repositoryRoot)) == true, "needs a git clone"))
    func walkingACopyFindsThePagesThatGitLists() throws {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("doc-pages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: copy) }
        // The Markdown files and a few others, so that the walk also passes directories without pages; like the work
        // copy, without the files that are deleted but still in git's index
        let files = try Self.gitFiles(in: repositoryRoot)
            .filter { $0.hasSuffix(".md") || $0.hasSuffix(".swift") || $0.hasSuffix(".yml") }
            .filter { FileManager.default.fileExists(atPath: repositoryRoot.appendingPathComponent($0).path) }
        for file in files {
            let target = copy.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: repositoryRoot.appendingPathComponent(file), to: target)
        }
        // What a build in the copy leaves behind, with pages of dependencies
        for leftover in [".build/checkouts/swift-syntax/README.md", ".swiftpm/xcode/notes.md", "DerivedData/Logs/build.md"] {
            let target = copy.appendingPathComponent(leftover)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("# Not a page\n".utf8).write(to: target)
        }
        #expect(try !Self.gitKnows(copy))
        let walked = try Self.pages(in: copy)
        #expect(walked == files.filter { $0.hasSuffix(".md") }.sorted())
        #expect(walked.contains("docs/recipes.md") && walked.contains(".github/PULL_REQUEST_TEMPLATE.md"))
        #expect(walked == (try Self.pages()).sorted())
    }

    /// Names with other than ASCII letters, and a link, which is listed under its own name.
    @Test func walkingListsNamesAsTheyAreAndLinksUnderTheirOwnName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("doc-walk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("docs/guías"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".build/checkouts"), withIntermediateDirectories: true)
        for page in ["docs/guías/über.md", "README.md", ".build/checkouts/README.md", "docs/notes.txt"] {
            try Data("# Page\n".utf8).write(to: root.appendingPathComponent(page))
        }
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("CLAUDE.md").path,
                                                   withDestinationPath: "README.md")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("linked").path,
                                                   withDestinationPath: "docs")
        #expect(Self.walkedPages(in: root) == ["CLAUDE.md", "README.md", "docs/guías/über.md"])
    }

    static let repositoryURL = "https://github.com/RyoHirota68/xcmutate/blob/main/"

    /// A file of changelog.d/ other than its README: an entry that the release puts into CHANGELOG.md.
    static func isChangelogEntry(_ page: String) -> Bool {
        page.hasPrefix("changelog.d/") && page != "changelog.d/README.md"
    }

    @Test func everyLinkPointsAtAFileAndAHeadingThatExist() throws {
        var problems: [String] = []
        let pages = try Self.pages()
        #expect(pages.contains("docs/recipes.md") && pages.contains("CONTRIBUTING.md"))
        for page in pages {
            let text = try String(contentsOf: repositoryRoot.appendingPathComponent(page), encoding: .utf8)
            for link in Self.links(in: text) {
                var target = link
                let base: String
                if target.hasPrefix(Self.repositoryURL) {
                    target.removeFirst(Self.repositoryURL.count)
                    base = ""
                } else if target.contains("://") || target.hasPrefix("mailto:") {
                    continue
                } else if Self.isChangelogEntry(page) {
                    // Collected into CHANGELOG.md at the top of the repository, so its links start there
                    base = ""
                } else {
                    base = (page as NSString).deletingLastPathComponent
                }
                let parts = target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                let file = parts[0].isEmpty ? page : Self.normalize((base as NSString).appendingPathComponent(parts[0]))
                let url = repositoryRoot.appendingPathComponent(file)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    problems.append("\(page): \(link): no file \(file)")
                    continue
                }
                guard parts.count == 2, file.hasSuffix(".md") else { continue }
                let anchors = Self.anchors(of: try String(contentsOf: url, encoding: .utf8))
                if !anchors.contains(parts[1]) {
                    problems.append("\(page): \(link): no heading #\(parts[1]) in \(file)")
                }
            }
        }
        #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
    }

    /// Each option in the "Use" column belongs to `run`, or to the subcommand that the same code span starts with
    /// (`xcmutate list --since …`); each input of the action that a row names is an input of action.yml.
    @Test(.enabled(if: CommandLineTests.executable != nil)) func everyOptionOnTheRecipesPageExists() throws {
        let executable = try #require(CommandLineTests.executable)
        let text = try String(contentsOf: repositoryRoot.appendingPathComponent("docs/recipes.md"), encoding: .utf8)
        var helps: [String: Set<String>] = [:]
        func options(of subcommand: String) throws -> Set<String> {
            if let known = helps[subcommand] { return known }
            let result = try #require(runProcess(executable, [subcommand, "--help"]))
            #expect(result.status == 0, "xcmutate \(subcommand) --help: \(result.output)")
            let found = Self.declaredOptions(inHelp: result.output)
            helps[subcommand] = found
            return found
        }
        let action = try String(contentsOf: repositoryRoot.appendingPathComponent("action.yml"), encoding: .utf8)
        var checked = 0
        for row in Self.tableRows(of: text) where row.count == 3 {
            for span in Self.codeSpans(in: row[1]) {
                let words = span.split(separator: " ").map(String.init)
                let subcommand = words.count > 1 && words[0] == "xcmutate" && !words[1].hasPrefix("-") ? words[1] : "run"
                for option in Self.matches(of: #"(?<![\w-])--[a-z][a-z-]*"#, in: span) {
                    #expect(try options(of: subcommand).contains(option), "\(option) is not an option of xcmutate \(subcommand) (\(span))")
                    checked += 1
                }
            }
            for input in Self.matches(of: #"input `[a-z-]+"#, in: row[1]) {
                let name = input.dropFirst("input `".count)
                #expect(action.contains("\n  \(name):\n"), "\(name) is not an input of action.yml")
            }
        }
        #expect(checked > 30)
        // `run --help` ends its introduction with a link to the page
        let help = try #require(runProcess(executable, ["run", "--help"])).output
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(help.contains("Which options to use for which task: \(Self.repositoryURL)docs/recipes.md USAGE:"))
    }

    // MARK: Reading Markdown

    /// The targets of inline links and images, outside code blocks and code spans.
    static func links(in text: String) -> [String] {
        proseLines(of: text).flatMap { line in
            matches(of: #"\]\(([^)\s]+)\)"#, in: removingCodeSpans(line)).map { String($0.dropFirst(2).dropLast()) }
        }
    }

    /// The anchors that GitHub gives the headings of a document: lower case, punctuation removed, spaces as
    /// hyphens, and `-1`, `-2` … after a repeated one.
    static func anchors(of text: String) -> Set<String> {
        var seen: [String: Int] = [:]
        var result: Set<String> = []
        for line in proseLines(of: text) where line.hasPrefix("#") {
            let title = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
            var slug = ""
            for character in title.lowercased() {
                if character == " " { slug.append("-") }
                else if character.isLetter || character.isNumber || character == "-" || character == "_" { slug.append(character) }
            }
            let count = seen[slug, default: 0]
            seen[slug] = count + 1
            result.insert(count == 0 ? slug : "\(slug)-\(count)")
        }
        return result
    }

    /// The cells of the rows of every table, without the header and separator rows.
    static func tableRows(of text: String) -> [[String]] {
        var rows: [[String]] = []
        var inTable = false
        for line in proseLines(of: text) {
            guard line.hasPrefix("|") else { inTable = false; continue }
            let cells = line.split(separator: "|", omittingEmptySubsequences: false).dropFirst().dropLast()
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if !inTable { inTable = true; continue }
            if cells.allSatisfy({ $0.allSatisfy { $0 == "-" || $0 == ":" } }) { continue }
            rows.append(cells)
        }
        return rows
    }

    /// The options that a help text declares: those at the start of its option lines (`  --name`, `  --a, --b`,
    /// `  --x/--no-x`), not those named in descriptions.
    static func declaredOptions(inHelp help: String) -> Set<String> {
        var result: Set<String> = []
        for line in help.split(separator: "\n") where line.hasPrefix("  -") {
            let head = line.dropFirst(2).components(separatedBy: "  ")[0]
            result.formUnion(matches(of: #"--[a-z][a-z-]*"#, in: head))
        }
        return result
    }

    static func codeSpans(in text: String) -> [String] {
        matches(of: "`[^`]+`", in: text).map { String($0.dropFirst().dropLast()) }
    }

    static func removingCodeSpans(_ line: String) -> String {
        line.replacingOccurrences(of: "`[^`]*`", with: "``", options: .regularExpression)
    }

    /// The lines outside fenced code blocks.
    static func proseLines(of text: String) -> [String] {
        var inFence = false
        return text.components(separatedBy: "\n").filter { line in
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inFence.toggle(); return false }
            return !inFence
        }
    }

    static func matches(of pattern: String, in text: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    /// `docs/../examples/ci.sh` as `examples/ci.sh`.
    static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            if part == ".." { _ = parts.popLast() } else if part != "." { parts.append(part) }
        }
        return parts.joined(separator: "/")
    }
}
