import Foundation

/// `--history <file>`: one line per run (JSON Lines) in a file that CI keeps between runs, and the change of the score
/// since the last run that can be compared with this one. Nothing that decides a verdict or a gate reads it.
public enum ScoreHistory {
    /// One run, as one line of the file.
    public struct Entry: Codable, Sendable, Equatable {
        /// 1.
        public var version = 1
        public var finishedAt: String
        public var commit: String?
        public var dirty: Bool?
        public var tool: String
        /// `all`, `files`, `diff` or `only`: `diff` and `only` are not compared (their mutants change with every change).
        public var scope: String
        /// What decides which mutants exist and how they are chosen: the paths named on the command line, the operators
        /// and the other arguments that make mutants (`reproduction.mutantArguments`), and `--max-mutants`. Runs are
        /// compared only when it is equal. (Not the files themselves: a file added under a named directory is a change
        /// of the project that the score should show.)
        public var series: Series
        public var files: Int
        public var mutants: Int
        public var counts: [String: Int]
        public var score: Double?
        public var reachedScore: Double?
        public var scoreInterval: RunReport.ScoreInterval?
        /// Every mutant of the selection got a verdict: not interrupted or cut short by a time limit, no RunnerError
        /// or NotActivated, no declaration left out because it did not compile, no file that could not be mutated, no
        /// `--only` key that names nothing, no check for state left by earlier runs that a resumed run could not repeat
        /// (written as complete before #652), not one shard of several. Only a complete run is taken as the run to
        /// compare with.
        public var complete: Bool

        public struct Series: Codable, Sendable, Equatable {
            /// What selects the files and the sample: the paths named on the command line (relative to the root,
            /// sorted), `--package <dir>`, `--exclude <pattern>` (of the command line and the config file) and
            /// `--max-mutants <n>` as given, whether or not the selection was large enough to be sampled. Empty for
            /// the default selection.
            public var targets: [String]?
            public var mutantArguments: [String]?
            /// The sample's limit, for a merge (whose targets do not hold `--max-mutants`).
            public var maxMutants: Int?
        }
    }

    /// The change since the run that this one is compared with; written into the reports.
    public struct Change: Codable, Sendable, Equatable {
        public var previous: Previous
        /// This run's score minus the previous one, in percentage points.
        public var points: Double
        /// Mutants with a verdict now and then.
        public var mutants: Int
        /// Both runs were samples whose 95 % intervals overlap: the change may be the difference between the samples.
        public var withinSampleNoise: Bool?

        public struct Previous: Codable, Sendable, Equatable {
            public var finishedAt: String
            public var commit: String?
            /// The tool's version then, when it was another than now.
            public var otherTool: String?
            public var score: Double
            public var mutants: Int
        }
    }

    public static func entry(for report: RunReport, targets: [String]? = nil) -> Entry {
        Entry(finishedAt: report.finishedAt, commit: report.commit?.sha, dirty: report.commit?.dirty, tool: report.tool.version,
              scope: report.scope,
              series: .init(targets: targets, mutantArguments: report.reproduction.map { withoutPaths($0.mutantArguments) },
                            maxMutants: targets == nil ? report.sampling?.limit : nil),
              files: report.files.count, mutants: report.results.count, counts: report.counts,
              score: report.score, reachedScore: report.reachedScore, scoreInterval: report.scoreInterval,
              // A run in which mutants got no verdict (RunnerError, NotActivated) has the score of the rest only.
              // What the gate and `AgentReport.incompleteReasons` read (#652), but a sample, which is a series of its own
              complete: !report.interrupted && report.pendingKeys.isEmpty && report.shard == nil && report.unexaminedFacts.isEmpty)
    }

    /// The arguments that make mutants, without `--root` and `--config` and their values: those name places, which
    /// differ between checkouts of the same project, and the series must not depend on them. (Which project of a
    /// repository the root is goes into `targets`, relative to the repository's top level.)
    static func withoutPaths(_ arguments: [String]) -> [String] {
        var out: [String] = []
        var skip = false
        for argument in arguments {
            if skip { skip = false; continue }
            if argument == "--root" || argument == "--config" { skip = true; continue }
            if argument.hasPrefix("--root=") || argument.hasPrefix("--config=") { continue }
            out.append(argument)
        }
        return out
    }

    /// What the generator options that come from the command line and the config file together say about which
    /// mutants exist, as entries of `Series.targets`.
    public static func generatorDescription(operators: [String], aridCalls: [String], excludedDeclarations: [String], maxSwitches: Int) -> [String] {
        ["operators " + operators.sorted().joined(separator: ",")]
            + aridCalls.sorted().map { "arid " + $0 }
            + excludedDeclarations.sorted().map { "excludeDeclaration " + $0 }
            + ["maxSwitchesPerExpression \(maxSwitches)"]
    }

    /// The lines of the file that can be read, oldest first. A line that is not an entry (written by a later version,
    /// or damaged) is skipped and counted.
    public static func read(_ text: String) -> (entries: [Entry], unreadable: Int) {
        var entries: [Entry] = []
        var unreadable = 0
        for line in text.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            if let entry = try? JSONDecoder().decode(Entry.self, from: Data(line.utf8)), entry.version == 1 { entries.append(entry) } else { unreadable += 1 }
        }
        return (entries, unreadable)
    }

    /// The change since the last complete run of the same series and scope; nil when there is none, or when this run
    /// is not one to compare (a diff, `--only`, cut short, a shard, a merge of shards started with other arguments, or
    /// without a score).
    public static func change(of current: Entry, after entries: [Entry]) -> Change? {
        guard ["all", "files"].contains(current.scope), current.complete, current.series.targets != nil,
              current.series.mutantArguments != nil, let score = current.score else { return nil }
        guard let previous = entries.last(where: { $0.scope == current.scope && $0.complete && $0.series == current.series && $0.score != nil }),
              let before = previous.score else { return nil }
        var noise: Bool?
        // Only samples have an interval
        if let now = current.scoreInterval, let then = previous.scoreInterval {
            noise = now.low <= then.high && then.low <= now.high
        }
        return Change(previous: .init(finishedAt: previous.finishedAt, commit: previous.commit, otherTool: previous.tool == current.tool ? nil : previous.tool,
                                      score: before, mutants: previous.mutants),
                      points: (score - before) * 100, mutants: current.mutants, withinSampleNoise: noise)
    }

    /// Appends one line, creating the file (and its directory) when it does not exist.
    public static func append(_ entry: Entry, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var line = try encoder.encode(entry)
        line.append(0x0A)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        // A file whose last line has no line break (cut short): start this one on a line of its own
        if try handle.offset() > 0, let last = try? Data(contentsOf: file).last, last != 0x0A { line.insert(0x0A, at: 0) }
        try handle.write(contentsOf: line)
    }

    /// One sentence for the text, Markdown and comment reports.
    public static func sentence(_ change: Change) -> String {
        let sign = change.points > 0.05 ? "+" : change.points < -0.05 ? "−" : "±"
        let size = String(format: "%.1f", abs(change.points))
        let commit = change.previous.commit.map { " at \(String($0.prefix(7)))" } ?? ""
        let date = String(change.previous.finishedAt.prefix(10))
        var text = "Change since the last comparable run (\(date)\(commit), \(String(format: "%.1f%%", change.previous.score * 100)) of \(change.previous.mutants) mutants): \(sign)\(size) points"
        if change.withinSampleNoise == true { text += "; both are samples and their 95% intervals overlap, so the change may be the difference between the samples" }
        else if change.withinSampleNoise == false { text += "; the 95% intervals of the two samples do not overlap" }
        if let tool = change.previous.otherTool { text += "; that run used \(ToolInfo.name) \(tool), and another version can make or choose other mutants" }
        return text + "."
    }
}
