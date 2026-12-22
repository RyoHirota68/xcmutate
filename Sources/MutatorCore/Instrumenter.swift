/// Embeds all mutants into the source as expression-level switches (mutant schemata).
///
/// - Switch form: `(__xcmutate.isOn(1) ? (mutated version 1) : __xcmutate.isOn(2) ? (mutated version 2) : (original expression))`
/// - Nesting is assembled from the inside out. Inner switches go only on the original-expression side; the mutated side is
///   "the original expression + the change of that one mutant only" (correct because only one mutant is ever active at a time).
/// - Done by text splicing (UTF-8 bytes) without adding newlines. The helper is appended at the end of the file,
///   so line numbers before the helper match the original source.
public enum Instrumenter {
    public static let helperTypeName = ToolNaming.helperTypeName
    public static let environmentVariable = ToolNaming.environmentPrefix + "ACTIVE"
    /// Environment variable that passes the path of the file to which reach/activation records are appended. Nothing is recorded if absent.
    public static let traceEnvironmentVariable = ToolNaming.environmentPrefix + "TRACE"
    /// When this is set, reach records become "per test" (used only for the baseline). The test process's standard error is
    /// directed to the record file so that test-start lines (XCTest's `Test Case '-[…]' started.`, Swift Testing's
    /// `◇ Test … started.`) and reach lines (`__xcmutate R <ID>`) appear in order in a single file.
    /// A reach line is written again on the first evaluation after someone else (i.e. a test-start line or the like) has written to the file
    /// (same idea as SupportDeclarations.swift in ericodx/swift-mutation-testing; MIT License).
    public static let testTraceEnvironmentVariable = ToolNaming.environmentPrefix + "TRACE_TESTS"
    /// Prefix of reach lines in per-test records.
    public static let testTraceMarker = ToolNaming.helperTypeName
    /// Environment variable that passes the path of the shared region (`--shared-process`): a file that the test
    /// process maps into memory. When it is set, the active mutant is read from the region at every evaluation, so a
    /// driver inside the test process can switch mutants without a new process, and evaluations are counted in the
    /// region instead of being written to the record file. Layout (64-bit integers): `[0]` the active mutant ID (-1: none),
    /// `[1]` the number of evaluations as active, `[2]` the number of counters, `[3]` reserved, `[4 + ID]` the number of
    /// evaluations of the switch `ID`.
    public static let sharedEnvironmentVariable = ToolNaming.environmentPrefix + "SHARED"
    /// Environment variable that passes the path of the file to which a run appends what it learns about the
    /// infection of the observed mutants (`InfectionObservation`). Without it, an observed switch returns the original
    /// value and evaluates nothing else.
    public static let infectionEnvironmentVariable = ToolNaming.environmentPrefix + "INFECTION"
    /// Number of 64-bit integers before the per-switch counters in the shared region.
    public static let sharedHeaderCount = 4
    public static let helperMarker = ToolNaming.helperMarker

    /// The names of the environment variables that one embedding reads.
    ///
    /// `run` gives every embedding a token and puts it into the names (`XCMUTATE_ACTIVE_<token>`). A test
    /// process hands its environment to the child processes it starts. A child built from the same embedding (the
    /// product's own executable) reads the same names and has the same mutant on, as it must; a child that holds
    /// another embedding (a program that a test instruments and compiles itself, or another project's build) reads
    /// other names and is not affected. Without a token (`instrument`, and the tool's own tests) the names are plain.
    public struct EnvironmentNames: Sendable, Equatable {
        public let token: String
        public let active: String
        public let trace: String
        public let testTrace: String
        public let shared: String
        public let infection: String

        public init(token: String = "") {
            self.token = token
            let suffix = token.isEmpty ? "" : "_" + token
            active = Instrumenter.environmentVariable + suffix
            trace = Instrumenter.traceEnvironmentVariable + suffix
            testTrace = Instrumenter.testTraceEnvironmentVariable + suffix
            shared = Instrumenter.sharedEnvironmentVariable + suffix
            infection = Instrumenter.infectionEnvironmentVariable + suffix
        }

        /// A token for the embedding that `run` makes in a work directory: the same for every build in that
        /// directory, different between directories (upper-case letters and digits, valid in a variable name).
        public static func token(forWorkDirectory path: String) -> String {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in path.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            return String(hash, radix: 36, uppercase: true)
        }
    }

    public static func switchCall(_ id: Int) -> String { "\(helperTypeName).isOn(\(id))" }

    /// The switch of a mutant: through the exported type in the body of an `@inlinable` declaration.
    static func switchCall(_ mutant: Mutant) -> String { "\(helperName(of: mutant)).isOn(\(mutant.id))" }

    static func helperName(of mutant: Mutant) -> String {
        mutant.inlinable == true ? exportedTypeName(file: mutant.file) : helperTypeName
    }

    /// The name of the type through which the bodies of `@inlinable` declarations of a file reach its helper.
    ///
    /// Such a body is compiled into other modules, so it may name only declarations that are public or
    /// `@usableFromInline`, and the helper is `fileprivate`. The type is `@usableFromInline internal`, and its
    /// functions only call the helper of the file: they are not `@inlinable`, so their bodies stay in the module, and
    /// another module that compiles such a body calls them, which reads the same switches as the module's own code.
    /// Its name is the file's own (an internal name is seen by every file of the module).
    public static func exportedTypeName(file: String) -> String {
        "\(helperTypeName)Exported_\(EnvironmentNames.token(forWorkDirectory: file))"
    }

    /// The exported type (`exportedTypeName(file:)`), appended after the helper when a file has such mutants.
    static func exportedHelperSource(file: String) -> String {
        let p = helperTypeName
        return [
            "@usableFromInline nonisolated internal enum \(exportedTypeName(file: file)) {",
            "    @usableFromInline static func isOn(_ id: Int) -> Bool { \(p).isOn(id) }",
            "    @usableFromInline static func observe<T>(_ value: T, _ id: Int, _ mutated: @autoclosure () -> T) -> T { \(p).observe(value, id, mutated()) }",
            "}",
            "",
        ].joined(separator: "\n")
    }

    /// Returns the text with the mutants embedded. Returns the original text unchanged if there are no mutants.
    public static func instrument(source: String, mutants: [Mutant], names: EnvironmentNames = EnvironmentNames(), observing: Set<Int> = []) -> String {
        instrumentWithBranches(source: source, mutants: mutants, names: names, observing: observing).text
    }

    /// The instrumented text, and the byte range in the output where each mutant's mutated branch lies.
    /// Used to identify the offending mutant, down to the column, from the position (line and column) of a compiler diagnostic.
    ///
    /// - Parameter observing: IDs of expression mutants whose original side also compares the original value with the
    ///   mutated one when a run asks for it (`InfectionObservation`):
    ///   `… : __xcmutate.observe((original expression), ID, (mutated version))`. The mutated version is evaluated only then.
    public static func instrumentWithBranches(source: String, mutants: [Mutant], names: EnvironmentNames = EnvironmentNames(), observing: Set<Int> = []) -> (text: String, branches: [Int: ByteRange]) {
        let result = instrumentWithRanges(source: source, mutants: mutants, names: names, observing: observing)
        return (result.text, result.branches)
    }

    /// As `instrumentWithBranches`, and also where the copy of each observed mutant's mutated version lies (the third
    /// argument of `observe`), so that a compiler error there can be told from one in the switch.
    public static func instrumentWithRanges(source: String, mutants: [Mutant], names: EnvironmentNames = EnvironmentNames(), observing: Set<Int> = []) -> (text: String, branches: [Int: ByteRange], copies: [Int: ByteRange]) {
        guard !mutants.isEmpty else { return (source, [:], [:]) }
        let bytes = Array(source.utf8)
        let forest = RegionForest(mutants: mutants)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count * 2)
        var branches: [Int: ByteRange] = [:]
        var copies: [Int: ByteRange] = [:]
        render(range: ByteRange(start: 0, end: bytes.count), children: forest.roots, bytes: bytes, observing: observing, into: &out, branches: &branches, copies: &copies)

        var result = String(decoding: out, as: UTF8.self)
        // By bytes ("\r\n" is one `Character`, not "\n"); a file that ends without a line break gets its own kind
        if let last = out.last, last != UInt8(ascii: "\n"), last != UInt8(ascii: "\r") { result += Self.usesCRLF(source) ? "\r\n" : "\n" }
        result += helperSource(names: names)
        if let inlinable = mutants.first(where: { $0.inlinable == true }) {
            result += exportedHelperSource(file: inlinable.file)
        }
        return (result, branches, copies)
    }

    /// Whether the first line break of the text is CRLF.
    static func usesCRLF(_ source: String) -> Bool {
        var previous: UInt8 = 0
        for byte in source.utf8 {
            if byte == UInt8(ascii: "\n") { return previous == UInt8(ascii: "\r") }
            previous = byte
        }
        return false
    }

    /// The helper appended at the end of the file.
    ///
    /// - `nonisolated`: callable from any context even in targets whose default actor isolation is MainActor
    /// - The environment variable is read only once at startup; after that only integer comparisons are done (a lesson from Muter PR #318)
    /// - **No import is added**: adding `import Foundation` would conflict in access level with the imports in other files of the same module
    ///   (`fileprivate import` vs. plain `import`, plain `import` vs. `internal import`) and cause the error
    ///   "ambiguous implicit access level for import of 'Foundation'". So the C functions used for reading the environment variable,
    ///   appending to the file and locking (`getenv` `fopen` `fputs` `fflush` `pthread_mutex_*`; the mutex's static initializer and
    ///   `O_APPEND` differ between Apple platforms and Linux and are chosen with `#if canImport(Darwin)`) are
    ///   declared with `@_silgen_name` and called (arguments and return values are only pointers and integers)
    /// - Recording (only when `XCMUTATE_TRACE` is set): the first time a switch is evaluated,
    ///   one line is appended: `R <ID>` (reached) or `A <ID>` (evaluated as active). Written only once per ID.
    ///   When not recording, the extra cost is a single nil check of a `static let` determined at startup
    /// - Recording per test (`XCMUTATE_TRACE_TESTS` as well): stderr goes into the trace, and a switch is recorded again
    ///   after something other than reach records was appended, that is, after a test boundary. Every mutated file has
    ///   a helper of its own that appends to the same file, so records that other helpers wrote do not count as a boundary
    ///   (the trace is opened for reading as well, `O_RDWR | O_APPEND`, to look at what was appended)
    public static func helperSource(importFoundation: Bool = false, names: EnvironmentNames = EnvironmentNames()) -> String {
        let p = helperTypeName
        let lines = [
            helperMarker,
            "@_silgen_name(\"getenv\") nonisolated fileprivate func \(p)Getenv(_ name: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?",
            "@_silgen_name(\"fopen\") nonisolated fileprivate func \(p)Fopen(_ path: UnsafePointer<CChar>, _ mode: UnsafePointer<CChar>) -> OpaquePointer?",
            "@_silgen_name(\"fputs\") nonisolated fileprivate func \(p)Fputs(_ s: UnsafePointer<CChar>, _ file: OpaquePointer) -> Int32",
            "@_silgen_name(\"fflush\") nonisolated fileprivate func \(p)Fflush(_ file: OpaquePointer) -> Int32",
            // The lock is a pthread_mutex everywhere. Not os_unfair_lock on Apple platforms: Foundation, os and
            // Synchronization of some SDKs serialize `os_unfair_lock_lock` with its C type, and a declaration of
            // the same name with another type stops the compiler (Xcode 26.2, iOS Simulator; #205). What differs
            // between Apple platforms and Linux (glibc, musl) is the static initializer and the flag O_APPEND
            "@_silgen_name(\"pthread_mutex_lock\") nonisolated fileprivate func \(p)Lock(_ lock: UnsafeMutableRawPointer) -> Int32",
            "@_silgen_name(\"pthread_mutex_unlock\") nonisolated fileprivate func \(p)Unlock(_ lock: UnsafeMutableRawPointer) -> Int32",
            "#if canImport(Darwin)",
            "nonisolated fileprivate func \(p)AppendFlag() -> Int32 { 8 }",
            "nonisolated fileprivate func \(p)LockSignature() -> Int { 0x32AAABA7 }",
            "#else",
            "nonisolated fileprivate func \(p)AppendFlag() -> Int32 { 1024 }",
            "nonisolated fileprivate func \(p)LockSignature() -> Int { 0 }",
            "#endif",
            "nonisolated fileprivate func \(p)Acquire(_ lock: UnsafeMutableRawPointer) { _ = \(p)Lock(lock) }",
            "nonisolated fileprivate func \(p)Release(_ lock: UnsafeMutableRawPointer) { _ = \(p)Unlock(lock) }",
            // PTHREAD_MUTEX_INITIALIZER: zeroed storage on Linux (pthread_mutex_t is 40 or 48 bytes there); on Apple
            // platforms the signature _PTHREAD_MUTEX_SIG_init in the first `long`, then zeros (64 bytes, 44 on
            // arm64_32). A zeroed mutex on Apple platforms is not initialized: pthread_mutex_lock returns EINVAL
            // without locking
            "nonisolated fileprivate func \(p)NewLock() -> UnsafeMutableRawPointer {",
            "    let lock = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 16)",
            "    lock.initializeMemory(as: UInt8.self, repeating: 0, count: 64)",
            "    lock.storeBytes(of: \(p)LockSignature(), as: Int.self)",
            "    return lock",
            "}",
            "@_silgen_name(\"open\") nonisolated fileprivate func \(p)Open(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32",
            "@_silgen_name(\"dup2\") nonisolated fileprivate func \(p)Dup2(_ from: Int32, _ to: Int32) -> Int32",
            "@_silgen_name(\"lseek\") nonisolated fileprivate func \(p)Lseek(_ fd: Int32, _ offset: Int64, _ whence: Int32) -> Int64",
            "@_silgen_name(\"write\") nonisolated fileprivate func \(p)Write(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int",
            "@_silgen_name(\"pread\") nonisolated fileprivate func \(p)Pread(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: Int64) -> Int",
            "@_silgen_name(\"mmap\") nonisolated fileprivate func \(p)Mmap(_ address: UnsafeMutableRawPointer?, _ length: Int, _ protection: Int32, _ flags: Int32, _ fd: Int32, _ offset: Int64) -> UnsafeMutableRawPointer?",
            "nonisolated fileprivate enum \(p) {",
            "    static let shared: \(p)Shared? = \(p)Getenv(\"\(names.shared)\").flatMap { \(p)Shared(path: String(cString: $0)) }",
            "    static let active: Int = \(p)Getenv(\"\(names.active)\").flatMap { Int(String(cString: $0)) } ?? -1",
            "    static let trace: \(p)Trace? = \(p)Getenv(\"\(names.trace)\").flatMap { \(p)Trace(path: String(cString: $0)) }",
            "    static let infection: \(p)Infection? = \(p)Getenv(\"\(names.infection)\").flatMap { \(p)Infection(path: String(cString: $0)) }",
            "    @inline(__always) static func isOn(_ id: Int) -> Bool {",
            "        if let s = shared { return s.evaluate(id) }",
            "        if let t = trace { t.record(id, active: id == active) }",
            "        return id == active",
            "    }",
            // Infection (only in the run that asks for it): compare the mutated value with the original one until they differ once.
            // One generic function without overloads keeps type checking cheap. A switch whose answer is known
            // (different once, or a value that cannot be compared exactly) is skipped from then on
            "    static func observe<T>(_ value: T, _ id: Int, _ mutated: @autoclosure () -> T) -> T {",
            "        if let o = infection, o.wants(id) { o.end(id, same: \(p)Same(value, mutated())) }",
            "        return value",
            "    }",
            "}",
            // Equal in every respect, not only by `==`: Bool, the integers, floating point by bit pattern (-0.0 and 0.0
            // differ, NaN equals itself), String by its UTF-8 bytes, and optionals of these. Anything else: nil (unknown)
            "nonisolated fileprivate func \(p)Same(_ a: Any, _ b: Any) -> Bool? {",
            "    if let x = a as? Bool, let y = b as? Bool { return x == y }",
            "    if let x = a as? Int, let y = b as? Int { return x == y }",
            "    if let x = a as? Double, let y = b as? Double { return x.bitPattern == y.bitPattern }",
            "    if let x = a as? String, let y = b as? String { return x.utf8.elementsEqual(y.utf8) }",
            "    if let x = a as? Float, let y = b as? Float { return x.bitPattern == y.bitPattern }",
            "    if let x = a as? Int64, let y = b as? Int64 { return x == y }",
            "    if let x = a as? Int32, let y = b as? Int32 { return x == y }",
            "    if let x = a as? Int16, let y = b as? Int16 { return x == y }",
            "    if let x = a as? Int8, let y = b as? Int8 { return x == y }",
            "    if let x = a as? UInt, let y = b as? UInt { return x == y }",
            "    if let x = a as? UInt64, let y = b as? UInt64 { return x == y }",
            "    if let x = a as? UInt32, let y = b as? UInt32 { return x == y }",
            "    if let x = a as? UInt16, let y = b as? UInt16 { return x == y }",
            "    if let x = a as? UInt8, let y = b as? UInt8 { return x == y }",
            // A cast of an `Any` unwraps an optional that holds a value; nil is left
            "    let aNil = \(p)IsNil(a), bNil = \(p)IsNil(b)",
            "    if aNil || bNil { return aNil == bNil }",
            "    return nil",
            "}",
            "nonisolated fileprivate func \(p)IsNil(_ v: Any) -> Bool {",
            "    let mirror = Mirror(reflecting: v)",
            "    return mirror.displayStyle == .optional && mirror.children.isEmpty",
            "}",
            "@_silgen_name(\"close\") nonisolated fileprivate func \(p)Close(_ fd: Int32) -> Int32",
            "nonisolated fileprivate final class \(p)Infection: @unchecked Sendable {",
            "    private let path: String",
            "    private let lock: UnsafeMutableRawPointer",
            "    private var begun = Set<Int>()",
            "    private var equal = Set<Int>()",
            "    private var done = Set<Int>()",
            "    init?(path: String) {",
            "        guard !path.isEmpty else { return nil }",
            "        self.path = path",
            "        lock = \(p)NewLock()",
            "    }",
            // `E` is written before the first comparison, so that the file shows whether any comparison took place
            "    func wants(_ id: Int) -> Bool {",
            "        \(p)Acquire(lock)",
            "        defer { \(p)Release(lock) }",
            "        if done.contains(id) { return false }",
            "        if begun.insert(id).inserted { write(\"E \", id) }",
            "        return true",
            "    }",
            // `I`: different once. `U`: a value that cannot be compared exactly (the switch is unknown). `S`: equal
            "    func end(_ id: Int, same: Bool?) {",
            "        \(p)Acquire(lock)",
            "        defer { \(p)Release(lock) }",
            "        switch same {",
            "        case false?: if done.insert(id).inserted { write(\"I \", id) }",
            "        case nil: if done.insert(id).inserted { write(\"U \", id) }",
            "        case true?: if equal.insert(id).inserted { write(\"S \", id) }",
            "        }",
            "    }",
            // Opened for each record and closed again (a few records per switch): no descriptor stays open in the
            // test process. The run creates the file; if it cannot be opened, nothing is recorded (unknown)
            "    private func write(_ kind: String, _ id: Int) {",
            "        let descriptor = \(p)Open(path, 1 | \(p)AppendFlag())",
            "        guard descriptor >= 0 else { return }",
            "        let line = kind + String(id) + \"\\n\"",
            "        _ = line.withCString { \(p)Write(descriptor, $0, line.utf8.count) }",
            "        _ = \(p)Close(descriptor)",
            "    }",
            "}",
            "nonisolated fileprivate final class \(p)Shared: @unchecked Sendable {",
            "    private let cells: UnsafeMutablePointer<Int>",
            "    private let lock: UnsafeMutableRawPointer",
            "    init?(path: String) {",
            "        let descriptor = \(p)Open(path, 2)",
            "        guard descriptor >= 0 else { return nil }",
            "        let size = \(p)Lseek(descriptor, 0, 2)",
            "        guard size >= \(sharedHeaderCount * 8), let memory = \(p)Mmap(nil, Int(size), 3, 1, descriptor, 0), Int(bitPattern: memory) != -1 else { return nil }",
            "        cells = memory.assumingMemoryBound(to: Int.self)",
            "        lock = \(p)NewLock()",
            "    }",
            "    func evaluate(_ id: Int) -> Bool {",
            "        let on = cells[0] == id",
            "        \(p)Acquire(lock)",
            "        if id >= 0, id < cells[2] { cells[\(sharedHeaderCount) + id] &+= 1 }",
            "        if on { cells[1] &+= 1 }",
            "        \(p)Release(lock)",
            "        return on",
            "    }",
            "}",
            "nonisolated fileprivate final class \(p)Trace: @unchecked Sendable {",
            "    private let file: OpaquePointer",
            "    private let lock: UnsafeMutableRawPointer",
            "    private var seen = Set<Int>()",
            "    private var descriptor: Int32 = -1",
            "    private var size: Int64 = -1",
            "    init?(path: String) {",
            "        guard !path.isEmpty, let file = \(p)Fopen(path, \"a\") else { return nil }",
            "        self.file = file",
            "        lock = \(p)NewLock()",
            "        if \(p)Getenv(\"\(names.testTrace)\") != nil {",
            "            descriptor = \(p)Open(path, 2 | \(p)AppendFlag())",
            "            if descriptor >= 0 { _ = \(p)Dup2(descriptor, 2) }",
            "        }",
            "    }",
            "    func record(_ id: Int, active: Bool) {",
            "        \(p)Acquire(lock)",
            "        defer { \(p)Release(lock) }",
            "        if descriptor >= 0 {",
            "            let end = \(p)Lseek(descriptor, 0, 2)",
            "            if end != size, !onlyRecords(from: size, to: end) { seen.removeAll(keepingCapacity: true) }",
            "            if seen.insert(id).inserted {",
            "                let line = \"\\n\(testTraceMarker) R \" + String(id) + \"\\n\"",
            "                _ = line.withCString { \(p)Write(descriptor, $0, line.utf8.count) }",
            "            }",
            "            size = \(p)Lseek(descriptor, 0, 2)",
            "            return",
            "        }",
            "        guard seen.insert(id).inserted else { return }",
            "        _ = \(p)Fputs((active ? \"A \" : \"R \") + String(id) + \"\\n\", file)",
            "        _ = \(p)Fflush(file)",
            "    }",
            "    private func onlyRecords(from start: Int64, to end: Int64) -> Bool {",
            "        guard start >= 0, end > start, end - start <= 65536 else { return false }",
            "        let count = Int(end - start)",
            "        let bytes = [UInt8](unsafeUninitializedCapacity: count) { buffer, initialized in",
            "            let read = \(p)Pread(descriptor, buffer.baseAddress!, count, start)",
            "            initialized = read > 0 ? read : 0",
            "        }",
            "        guard bytes.count == count else { return false }",
            "        let prefix = Array(\"\(testTraceMarker) R \".utf8)",
            "        for line in bytes.split(separator: 10) {",
            "            guard line.count > prefix.count, line.starts(with: prefix), line.dropFirst(prefix.count).allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return false }",
            "        }",
            "        return true",
            "    }",
            "}",
            "",
        ]
        return lines.joined(separator: "\n")
    }

    /// Whether the file already imports Foundation (including imports with an access level).
    /// If it does, the helper's import is not added (importing twice in the same file can produce a warning).
    static func importsFoundation(_ source: String) -> Bool {
        for line in source.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let importIndex = words.firstIndex(of: "import"), importIndex + 1 < words.count else { continue }
            let leading = words[..<importIndex]
            let allowedLeading: Set<Substring> = [
                "@preconcurrency", "@_exported", "@testable", "@_implementationOnly",
                "public", "package", "internal", "fileprivate", "private",
            ]
            guard leading.allSatisfy({ allowedLeading.contains($0) || $0.hasPrefix("@") }) else { continue }
            let module = words[importIndex + 1]
            // A partial import such as `import struct Foundation.Date` does not make ProcessInfo visible, so it is not counted.
            if module == "Foundation" || module.hasPrefix("Foundation.") { return true }
        }
        return false
    }

    private static func render(range: ByteRange, children: [RegionNode], bytes: [UInt8], observing: Set<Int>, into out: inout [UInt8], branches: inout [Int: ByteRange], copies: inout [Int: ByteRange]) {
        var cursor = range.start
        for child in children {
            out.append(contentsOf: bytes[cursor..<child.range.start])
            renderSwitch(child, bytes: bytes, observing: observing, into: &out, branches: &branches, copies: &copies)
            cursor = child.range.end
        }
        out.append(contentsOf: bytes[cursor..<range.end])
    }

    private static func renderSwitch(_ node: RegionNode, bytes: [UInt8], observing: Set<Int>, into out: inout [UInt8], branches: inout [Int: ByteRange], copies: inout [Int: ByteRange]) {
        if let statement = node.mutants.first(where: \.isStatement) {
            precondition(node.mutants.count == 1, "a statement mutant must not share its range with other mutants")
            if statement.operator.replacesStatement {
                // Statement replacement: `if __xcmutate.isOn(ID) { mutated version } else { original statement }`
                out.append(contentsOf: Array("if \(switchCall(statement)) { ".utf8))
                let start = out.count
                out.append(contentsOf: Array(statement.mutatedExpression.utf8))
                branches[statement.id] = ByteRange(start: start, end: out.count)
                out.append(contentsOf: Array(" } else { ".utf8))
                render(range: node.range, children: node.children, bytes: bytes, observing: observing, into: &out, branches: &branches, copies: &copies)
                out.append(contentsOf: Array(" }".utf8))
                return
            }
            if statement.operator.guardsCase {
                // Case removal: add ` where !__xcmutate.isOn(ID)` after each pattern (falls through to default)
                precondition(node.children.isEmpty, "a case pattern must not contain other mutants")
                var cursor = node.range.start
                for offset in (statement.guardOffsets ?? []).sorted() {
                    out.append(contentsOf: bytes[cursor..<offset])
                    out.append(contentsOf: Array(" where !\(switchCall(statement))".utf8))
                    cursor = offset
                }
                out.append(contentsOf: bytes[cursor..<node.range.end])
                return
            }
            // Statement removal / emptying the body: `if !__xcmutate.isOn(ID) { statement }` (no newline is added)
            out.append(contentsOf: Array("if !\(switchCall(statement)) { ".utf8))
            render(range: node.range, children: node.children, bytes: bytes, observing: observing, into: &out, branches: &branches, copies: &copies)
            out.append(contentsOf: Array(" }".utf8))
            return
        }
        out.append(contentsOf: Array("(".utf8))
        for mutant in node.mutants {
            out.append(contentsOf: Array("\(switchCall(mutant)) ? (".utf8))
            let start = out.count
            out.append(contentsOf: Array(mutant.mutatedExpression.utf8))
            branches[mutant.id] = ByteRange(start: start, end: out.count)
            out.append(contentsOf: Array(") : ".utf8))
        }
        // Observed mutants: the original side becomes `observe(observe(original, 2, m2), 1, m1)` (an argument needs no
        // parentheses of its own; each level of nesting counts against the parser's limit)
        let observed = node.mutants.filter { observing.contains($0.id) }
        guard !observed.isEmpty else {
            out.append(contentsOf: Array("(".utf8))
            render(range: node.range, children: node.children, bytes: bytes, observing: observing, into: &out, branches: &branches, copies: &copies)
            out.append(contentsOf: Array("))".utf8))
            return
        }
        for mutant in observed { out.append(contentsOf: Array("\(helperName(of: mutant)).observe(".utf8)) }
        render(range: node.range, children: node.children, bytes: bytes, observing: observing, into: &out, branches: &branches, copies: &copies)
        for mutant in observed.reversed() {
            out.append(contentsOf: Array(", \(mutant.id), ".utf8))
            let start = out.count
            out.append(contentsOf: Array(mutant.mutatedExpression.utf8))
            copies[mutant.id] = ByteRange(start: start, end: out.count)
            out.append(contentsOf: Array(")".utf8))
        }
        out.append(contentsOf: Array(")".utf8))
    }
}

/// Mutants on the same range merged into one, arranged as a tree by range containment.
final class RegionNode {
    let range: ByteRange
    var mutants: [Mutant]
    var children: [RegionNode] = []

    init(range: ByteRange, mutants: [Mutant]) {
        self.range = range
        self.mutants = mutants
    }
}

struct RegionForest {
    var roots: [RegionNode] = []

    init(mutants: [Mutant]) {
        var groups: [ByteRange: [Mutant]] = [:]
        for m in mutants { groups[m.region, default: []].append(m) }
        let nodes = groups.keys.sorted().map { range in
            RegionNode(range: range, mutants: groups[range]!.sorted { $0.id < $1.id })
        }
        var stack: [RegionNode] = []
        for node in nodes {
            while let top = stack.last, !top.range.contains(node.range) {
                // Ranges are syntax tree nodes, so if they overlap, one always contains the other. Partial overlap is invalid.
                precondition(node.range.start >= top.range.end, "regions partially overlap: \(top.range) and \(node.range)")
                stack.removeLast()
            }
            if let top = stack.last {
                precondition(top.range.contains(node.range), "regions must nest or be disjoint")
                top.children.append(node)
            } else {
                roots.append(node)
            }
            stack.append(node)
        }
    }
}
