import Foundation
@testable import MutatorCore
import Testing

/// 埋め込んだプログラムを実際にコンパイル・実行し、
/// 「スイッチで1件を有効にした結果」と「そのミュータント1件だけを素朴に書き換えたプログラムの結果」が
/// 一致することを確かめる（入れ子の組み立てが正しいことの検査）。
@Suite("実行による検査（swiftc）", .serialized)
struct ExecutionOracleTests {
    static var available: Bool { swiftcAvailable }

    static let program = """
    // 日本語のコメント: 位置がずれないこと 🎌
    func classify(_ a: Int, _ b: Int, _ items: [Int]) -> [String] {
        var out: [String] = []
        if a > b && !items.isEmpty {
            out.append("gt:\\(items.filter { $0 > b }.count == 0)")
        }
        let ok = a >= b ? true : false
        let long = a > 0 &&
            b < 1 // コメント
        out.append("\\(ok)\\(long)")
        for v in items where v != a {
            guard v >= 0 else { continue }
            out.append(v <= b ? "le" : "gt")
        }
        if let last = items.last, last == a || last < 0 { out.append("last") }
        let r = { (x: Int) -> Bool in
            let doubled = x * 2
            return doubled > a
        }(b)
        out.append(r ? "r" : "nr")
        out.append(a > b ? (b > 0 ? "x" : "y") : "z")
        return out
    }
    enum Kind { case has, no, unknown }
    func scan(_ xs: [Int], _ key: String?) -> Kind {
        var hasUnknown = false
        for x in xs {
            guard let k = key, k.lowercased() == "go", x != 99 else { return .no }
            switch x {
            case 0: continue
            case 1: hasUnknown = true
            default: break
            }
            if x > 5 { return .has }
        }
        return hasUnknown ? .unknown : .no
    }
    // Optional チェーン・if / switch の式・末尾クロージャ・暗黙のメンバー式・算術・?? ・min / max
    struct Person { var name: String; var tags: [String] }
    enum Level { case low, high }
    func probe(_ p: Person?, _ n: Int?, _ flags: [Bool]) -> String {
        let lower = p?.name.lowercased().hasPrefix("a")
        let desc = p?.name.uppercased().debugDescription ?? "-"
        let count = p?.tags.first?.lowercased().count ?? 0
        let v = n ?? 7
        let m = min(max(v, 0), 10) * 2 + 1
        let trues = flags.filter { $0 }.count
        let level: Level = v > 5 ? .high : .low
        let kind = if v > 5 { "big" } else { "small" }
        let sw = switch v { case 0: "zero"; default: "other" }
        guard flags.contains(true) else { return "none \\(m) \\(level)" }
        if p?.tags.isEmpty ?? true { return "notags \\(kind)" }
        return "\\(String(describing: lower)) \\(desc) \\(count) \\(m) \\(trues) \\(kind) \\(sw) \\(level)"
    }
    func isEnabled(_ flags: [Bool]) -> Bool { flags.contains(true) }
    // empty-body, compound-assignment, try-optional-nil, condition-constant, switch-case-removal
    struct Boom: Error {}
    final class Acc {
        var total = 0
        var on = false
        func bump(_ n: Int) {
            on = true
            total += n // 複合代入
            total *= 2
        }
        func reset() { total = 0 }
        // The only statement of a case: written as plain code, its removal leaves `break`; and a statement before
        // another on its line, whose removal takes the `;` along
        func tap(_ n: Int) {
            switch n {
            case 0:
                reset()
            case 2:
                reset(); total += 5
            default:
                total += 1
            }
        }
        func parse(_ s: String) throws -> Int { guard let v = Int(s) else { throw Boom() }; return v }
        func read(_ s: String) -> Int {
            let v: Int? = try? parse(s)
            // 型の注釈は、素朴に `nil` に書き換えた版（比較の相手）をコンパイルできるようにするため
            guard let w: Int = try? parse(s + "0") else { return -1 }
            if w > 100 { reset() }
            return (v ?? 0) + w
        }
        func grade() -> String {
            switch total {
            case 0, 2: return "low"
            case 4: return "four"
            default: return "many"
            }
        }
    }
    func label(_ k: Kind) -> String { switch k { case .has: return "H"; case .no: return "N"; case .unknown: return "U" } }
    // return-case, implicit-return-value, closure-statement-removal
    enum Outcome { case none, value(Int), failure(String) }
    func decide(_ x: Int?, _ limit: Int) -> Outcome {
        guard let x else { return .none }
        if x < 0 { return .failure("neg") }
        if x > limit { return .value(limit) }
        return .value(x)
    }
    struct Box {
        var items: [Int]
        var total: Int { items.reduce(0, +) }
        var first: Int? { items.first }
        func names() -> [String] { items.map { String($0) } }
        subscript(i: Int) -> Int? { items.dropFirst(i).first }
        func collect(_ limit: Int) -> [Int] {
            var result: [Int] = []
            items.forEach { element in result.append(element) }
            items.forEach { element in
                switch element {
                case 1:
                    result.append(-1)
                default:
                    break
                }
                result.append(0)
            }
            let take: (Int) -> Int? = { value in
                guard value > 0 else { return nil }
                result.append(value)
                for step in 0..<value { result.append(step) }
                return value
            }
            _ = take(limit)
            return result
        }
    }
    func show(_ o: Outcome) -> String { switch o { case .none: return "none"; case let .value(v): return "v\\(v)"; case let .failure(m): return "f" + m } }
    // collection-method
    func ends(_ xs: [Int], _ s: String?) -> String {
        let head = xs.prefix(2).map(String.init).joined() + "/" + String(xs.dropLast().count)
        let low = xs.min() ?? -1
        let all = xs.allSatisfy { $0 > 0 } ? "A" : xs.contains(where: { $0 < 0 }) ? "N" : "M"
        let kept = xs.filter { $0 % 2 == 0 }.sorted().reversed().map(String.init).joined()
        let mark = s?.hasPrefix("a") == true ? "a" : "-"
        return head + "|\\(low)|" + all + "|" + kept + "|" + mark
    }
    // bitwise, bitwise-assignment
    func bits(_ a: UInt8, _ b: UInt8, _ n: UInt8) -> String {
        var m = a & b
        m |= a << n
        m &= ~b
        m <<= n &>> 1
        return "\\(m) \\((a | b) >> n) \\(a &<< n)"
    }
    // argument-removal
    func scaled(_ x: Int, by factor: Int = 2, offset: Int = 0) -> Int { x * factor + offset }
    func scaleAll(_ x: Int) -> String { "\\(scaled(x, by: 3, offset: 1)) \\(scaled(x, offset: 5))" }
    for (a, b, items) in [(3, 1, [1, 2, 3]), (1, 3, [0, -1, 5]), (2, 2, []), (0, -1, [0]), (-2, 0, [4, -2])] {
        print(classify(a, b, items).joined(separator: ","))
    }
    for (xs, key) in [([0, 1, 7], "GO"), ([1, 2], "go"), ([3], "no"), ([0, 99], "Go"), ([2, 1], nil)] as [([Int], String?)] {
        print(label(scan(xs, key)))
    }
    for (p, n, flags) in [(Person(name: "Ab", tags: ["X"]), 3, [true]), (nil, nil, [false]), (Person(name: "b", tags: []), 0, [true, false]),
                          (Person(name: "ab", tags: ["Yz", "q"]), 12, [true, true])] as [(Person?, Int?, [Bool])] {
        print(probe(p, n, flags), isEnabled(flags))
    }
    let acc = Acc()
    for s in ["0", "x", "1", "22"] { acc.bump(acc.read(s)); print(acc.total, acc.on, acc.grade()) }
    for n in [1, 0, 2] { acc.tap(n); print(acc.total) }
    for (x, limit) in [(nil, 1), (-1, 1), (5, 3), (2, 3)] as [(Int?, Int)] { print(show(decide(x, limit))) }
    let box = Box(items: [3, 1])
    print(box.total, box.first ?? -1, box.names(), box[0] ?? -1, box[5] ?? -1, box.collect(2))
    for (xs, s) in [([4, 1, 2, 6], "ab"), ([3, -2, 8], "ba"), ([], nil)] as [([Int], String?)] { print(ends(xs, s)) }
    for (a, b, n) in [(0b1100, 0b1010, 1), (0xF0, 0x0F, 3), (0, 0xFF, 0), (0xFF, 0x81, 2)] as [(UInt8, UInt8, UInt8)] { print(bits(a, b, n)) }
    for x in [0, 1, 7] { print(scaleAll(x)) }

    """

    func compileAndRun(_ source: String, in dir: URL, name: String, environment: [String: String] = [:], warningsAsErrors: Bool = true) throws -> String {
        let src = dir.appendingPathComponent("\(name).swift")
        let exe = dir.appendingPathComponent(name)
        try source.write(to: src, atomically: true, encoding: .utf8)
        let compile = try #require(runSwiftc(["-swift-version", "6"] + (warningsAsErrors ? ["-warnings-as-errors"] : []) + ["-o", exe.path, src.path]))
        try #require(compile.status == 0, "compile failed for \(name):\n\(compile.output)\n\(source)")
        let run = try #require(runProcess(exe.path, [], environment: environment))
        try #require(run.status == 0, "run failed for \(name): \(run.output)")
        return run.output
    }

    /// How many of the naively rewritten programs are compiled and run at a time. Each compile is one `swiftc` process
    /// that keeps about one processor busy, and the other suites run beside this one: at most four, and one processor
    /// left to the rest of the test process. `XCMUTATE_TEST_ORACLE_COMPILES` sets another number (1: one after the
    /// other, the serial reference to compare with).
    static let compileWidth: Int = {
        if let value = ProcessInfo.processInfo.environment[ToolNaming.environmentPrefix + "TEST_ORACLE_COMPILES"], let width = Int(value), width > 0 {
            return width
        }
        return max(1, min(4, ProcessInfo.processInfo.activeProcessorCount - 1))
    }()

    /// A process that ran: its exit status and its output (standard output and standard error).
    struct Ran: Sendable, Equatable {
        var status: Int32
        var output: String
        init(_ result: (status: Int32, output: String)) { (status, output) = result }
    }

    /// What one mutant gave: the instrumented program with its switch on, and the program rewritten for that mutant
    /// alone, compiled and run on its own. `nil` where a process could not be started (or the source not written).
    struct Outcome: Sendable {
        var viaSwitch: Ran?
        var compile: Ran?
        var reference: Ran?
    }

    /// Runs every mutant of `mutants` (`outcome(of:…)`), `width` at a time, each on a thread of its own. The outcomes
    /// are returned by mutant ID: `problems` reads them in the order of `mutants`, whatever order they finished in.
    /// (Waiting for a process blocks its thread: on a thread of the cooperative pool, which the other suites run on, it
    /// would hold that thread from them.)
    static func outcomes(of mutants: [Mutant], instrumented: String, in dir: URL, width: Int,
                         reference: @escaping @Sendable (Mutant) -> String) async -> [Int: Outcome] {
        await withTaskGroup(of: (Int, Outcome).self) { group in
            var outcomes: [Int: Outcome] = [:]
            for (index, mutant) in mutants.enumerated() {
                if index >= width, let (id, outcome) = await group.next() { outcomes[id] = outcome }
                group.addTask {
                    let source = reference(mutant)   // here, in the test's task: applySingle records an issue of the test
                    return await withCheckedContinuation { continuation in
                        Thread { continuation.resume(returning: (mutant.id, outcome(of: mutant, instrumented: instrumented, in: dir, source: source))) }
                            .start()
                    }
                }
            }
            for await (id, outcome) in group { outcomes[id] = outcome }
            return outcomes
        }
    }

    /// Runs the instrumented program with the switch of `mutant` on, and compiles `source` to `m<ID>` in `dir` and
    /// runs it. The files are the mutant's own, and each process gets its own environment.
    static func outcome(of mutant: Mutant, instrumented: String, in dir: URL, source: String) -> Outcome {
        var outcome = Outcome()
        outcome.viaSwitch = runProcess(instrumented, [], environment: [Instrumenter.environmentVariable: String(mutant.id)]).map(Ran.init)
        let src = dir.appendingPathComponent("m\(mutant.id).swift")
        let exe = dir.appendingPathComponent("m\(mutant.id)")
        guard (try? source.write(to: src, atomically: true, encoding: .utf8)) != nil else { return outcome }
        // 素朴に書き換えた版は、文の削除で「変更されない var」などの警告が出うるので警告をエラーにしない。
        outcome.compile = runSwiftc(["-swift-version", "6", "-o", exe.path, src.path]).map(Ran.init)
        if outcome.compile?.status == 0 { outcome.reference = runProcess(exe.path, []).map(Ran.init) }
        return outcome
    }

    /// The problems of `outcomes`, one for each mutant that has one, in the order of `mutants`; each names its mutant.
    /// The rewritten program must compile and exit with 0, and the instrumented one with the switch on must exit the
    /// same way and print the same output.
    static func problems(_ outcomes: [Int: Outcome], of mutants: [Mutant], references: (Mutant) -> String) -> [String] {
        mutants.compactMap { mutant in
            let name = "mutant \(mutant.id) (\(mutant.operator.rawValue) at line \(mutant.start.line))"
            guard let outcome = outcomes[mutant.id] else { return "\(name): no outcome" }
            guard let viaSwitch = outcome.viaSwitch else { return "\(name): the instrumented program could not be started" }
            guard let compile = outcome.compile else { return "\(name): the rewritten source could not be written or swiftc not started" }
            guard compile.status == 0 else { return "\(name): the rewritten program did not compile:\n\(compile.output)\n\(references(mutant))" }
            guard let reference = outcome.reference else { return "\(name): the rewritten program could not be started" }
            guard reference.status == 0 else { return "\(name): the rewritten program exited with \(reference.status): \(reference.output)" }
            guard viaSwitch.status == reference.status else {
                return "\(name): with its switch on the instrumented program exited with \(viaSwitch.status): \(viaSwitch.output)"
            }
            guard viaSwitch.output == reference.output else { return "\(name) differs:\n\(viaSwitch.output)\nexpected:\n\(reference.output)" }
            return nil
        }
    }

    @Test(.enabled(if: available), .timeLimit(.minutes(10)))
    func switchesBehaveLikeSingleMutations() async throws {
        let dir = Scratch.unique("xcmutate-oracle")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 既定で無効の演算子も含めて全部の演算子で確かめる
        let result = FileProcessor(options: GeneratorOptions(operators: Set(MutationOperator.allCases)))
            .process(source: Self.program, file: "main.swift", firstID: 0)
        expectValidInstrumentation(result)
        #expect(result.mutants.count >= 20)

        let original = try compileAndRun(Self.program, in: dir, name: "original")
        let neutral = try compileAndRun(result.instrumented, in: dir, name: "instrumented")
        #expect(neutral == original, "全ミュータント無効の結果が元のプログラムと違う")

        let instrumentedExe = dir.appendingPathComponent("instrumented").path
        let reference: @Sendable (Mutant) -> String = { applySingle(Self.program, $0) }
        let outcomes = await Self.outcomes(of: result.mutants, instrumented: instrumentedExe, in: dir, width: Self.compileWidth, reference: reference)
        for problem in Self.problems(outcomes, of: result.mutants, references: reference) { Issue.record(Comment(rawValue: problem)) }
        let killedByOutput = result.mutants.count { mutant in outcomes[mutant.id]?.reference.map { $0.output != original } ?? false }
        // ほとんどのミュータントは出力を変える（スイッチが本当に効いている）。
        #expect(killedByOutput >= result.mutants.count / 2)
        #expect(result.mutants.contains { $0.isStatement })
        // A removed statement that was the only one of its case is written as `break`, for both operators that remove one
        for op in [MutationOperator.sideEffectRemoval, .closureStatementRemoval] {
            #expect(result.mutants.contains { $0.operator == op && $0.replacement == "break" }, "no \(op.rawValue) of the only statement of a case")
        }
        for op in [MutationOperator.emptyBody, .compoundAssignment, .switchCaseRemoval, .tryOptionalNil, .conditionConstant, .guardRemoval,
                   .returnCase, .implicitReturnValue, .closureStatementRemoval, .collectionMethod, .bitwise, .bitwiseAssignment, .argumentRemoval] {
            #expect(result.mutants.contains { $0.operator == op }, "no \(op.rawValue) mutant in the oracle program")
        }

        // 到達の記録: 全ミュータント無効で実行すると、評価されたスイッチの ID が `R <ID>` で1回ずつ書かれる。
        let tracePath = dir.appendingPathComponent("neutral.trace").path
        let traced = try #require(runProcess(instrumentedExe, [], environment: [Instrumenter.traceEnvironmentVariable: tracePath]))
        #expect(traced.output == original, "記録しても出力が変わらない")
        let neutralLines = try String(contentsOfFile: tracePath, encoding: .utf8).split(separator: "\n")
        #expect(neutralLines.allSatisfy { $0.hasPrefix("R ") })
        #expect(Set(neutralLines).count == neutralLines.count, "ID ごとに1回だけ書く")
        let reached = Set(neutralLines.compactMap { Int($0.dropFirst(2)) })
        #expect(reached.count >= result.mutants.count * 3 / 4)

        // 有効化の記録: 有効にした ID は `A <ID>` で書かれる。
        let target = try #require(result.mutants.first { reached.contains($0.id) })
        let activePath = dir.appendingPathComponent("active.trace").path
        _ = runProcess(instrumentedExe, [], environment: [
            Instrumenter.traceEnvironmentVariable: activePath, Instrumenter.environmentVariable: String(target.id),
        ])
        let activeLines = try String(contentsOfFile: activePath, encoding: .utf8).split(separator: "\n")
        #expect(activeLines.contains("A \(target.id)"))
    }

    /// The check of each mutant names the mutant whose rewritten program prints something else, or exits with
    /// another status, and only that one, also when the mutants run side by side.
    @Test(.enabled(if: available), .timeLimit(.minutes(5)))
    func aMismatchOrAFailedRunNamesItsMutant() async throws {
        let dir = Scratch.unique("oracle-injection")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let program = """
        func f(_ a: Int, _ b: Int) -> Bool { a > b && b != 0 }
        print(f(2, 1), f(1, 2), f(3, 0), f(2, 2))

        """
        let result = FileProcessor(options: GeneratorOptions()).process(source: program, file: "main.swift", firstID: 0)
        expectValidInstrumentation(result)
        try #require(result.mutants.count >= 3)
        _ = try compileAndRun(result.instrumented, in: dir, name: "instrumented")

        // One rewritten program prints a line more, another exits with 3 after printing the same output.
        let printsMore = result.mutants[0].id, exits = result.mutants[result.mutants.count - 1].id
        let reference: @Sendable (Mutant) -> String = { mutant in
            let source = applySingle(program, mutant)
            if mutant.id == printsMore { return source + "print(\"injected\")\n" }
            if mutant.id == exits { return "#if canImport(Darwin)\nimport Darwin\n#else\nimport Glibc\n#endif\n" + source + "exit(3)\n" }
            return source
        }
        let outcomes = await Self.outcomes(of: result.mutants, instrumented: dir.appendingPathComponent("instrumented").path, in: dir,
                                           width: max(2, Self.compileWidth), reference: reference)
        #expect(outcomes.count == result.mutants.count)
        let problems = Self.problems(outcomes, of: result.mutants, references: reference)
        #expect(problems.count == 2, "\(problems)")
        #expect(problems.contains { $0.hasPrefix("mutant \(printsMore) (") && $0.contains("differs") }, "\(problems)")
        #expect(problems.contains { $0.hasPrefix("mutant \(exits) (") && $0.contains("exited with 3") }, "\(problems)")
        #expect(outcomes[exits]?.reference?.output == outcomes[exits]?.viaSwitch?.output, "only the exit status tells this one apart")
    }
}
