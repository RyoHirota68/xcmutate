import Foundation
@testable import MutatorCore
import SwiftParser
import Testing

@Suite("埋め込みと静的検査")
struct InstrumentationTests {
    @Test func helperIsAppendedAtTheEndAndLinesArePreserved() {
        let source = "func f(_ a: Int) -> Bool {\n    a > 0\n}"
        let result = process(source)
        expectValidInstrumentation(result)
        let lines = result.instrumented.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines[0] == "func f(_ a: Int) -> Bool {")
        #expect(lines[1] == "    (__xcmutate.isOn(0) ? (a >= 0) : (a > 0))")
        #expect(lines[2] == "}")
        #expect(lines[3] == Substring(Instrumenter.helperMarker))
        #expect(result.instrumented.contains("nonisolated fileprivate enum __xcmutate"))
        #expect(result.instrumented.contains("__xcmutateGetenv(\"XCMUTATE_ACTIVE\")"))
        #expect(result.verification.helperCount == 1)
    }

    @Test func noMutantsMeansUnchangedSource() {
        let source = "let x = 1 + 2\n"
        let result = process(source)
        #expect(result.mutants.isEmpty)
        #expect(result.instrumented == source)
        #expect(result.verification.isValid)
    }

    /// ヘルパーは import を足さない（他のファイルの import とアクセスレベルが食い違うとエラーになるため）。
    @Test(arguments: ["import Foundation\n", "internal import Foundation\n", "import SwiftUI\n", ""])
    func helperNeverAddsImports(header: String) {
        let result = process(header + "func f(_ a: Int) -> Bool { a > 0 }\n")
        expectValidInstrumentation(result)
        #expect(!result.instrumented.contains("import Foundation\n@_silgen_name"))
        #expect(result.instrumented.components(separatedBy: "import ").count == header.components(separatedBy: "import ").count)
    }

    @Test func verifierDetectsMissingDuplicatedAndUnexpectedIDs() {
        let source = "func f(_ a: Int) -> Bool { a > 0 }\n"
        let good = process(source)
        let helper = Instrumenter.helperSource(importFoundation: true)

        let missing = InstrumentationVerifier.verify(original: source, instrumented: good.instrumented, expectedIDs: [0, 1])
        #expect(missing.missingIDs == [1])
        #expect(!missing.isValid)

        let duplicatedText = "func f(_ a: Int) -> Bool { (__xcmutate.isOn(0) ? (a >= 0) : (__xcmutate.isOn(0) ? (a < 0) : (a > 0))) }\n" + helper
        let duplicated = InstrumentationVerifier.verify(original: source, instrumented: duplicatedText, expectedIDs: [0])
        #expect(duplicated.duplicatedIDs == [0])

        let unexpected = InstrumentationVerifier.verify(original: source, instrumented: good.instrumented, expectedIDs: [])
        #expect(unexpected.unexpectedIDs == [0])
        #expect(!unexpected.isValid)
    }

    @Test func verifierIgnoresSwitchTextInStringsAndComments() {
        let source = "func f(_ a: Int) -> Bool { a > 0 }\n"
        let text = "let s = \"__xcmutate.isOn(0)\" // __xcmutate.isOn(0)\n" + process(source).instrumented
        let result = InstrumentationVerifier.verify(original: "let s = \"__xcmutate.isOn(0)\" // __xcmutate.isOn(0)\n" + source,
                                                    instrumented: text, expectedIDs: [0])
        #expect(result.isValid, "\(result.problems)")
    }

    @Test func verifierDetectsSyntaxErrorsAndLineChanges() {
        let source = "func f(_ a: Int) -> Bool {\n    a > 0\n}\n"
        let helper = Instrumenter.helperSource(importFoundation: true)
        let broken = "func f(_ a: Int) -> Bool {\n    (__xcmutate.isOn(0) ? (a >= 0) : (a > 0)\n}\n" + helper
        #expect(InstrumentationVerifier.verify(original: source, instrumented: broken, expectedIDs: [0]).hasSyntaxError)
        let shifted = "func f(_ a: Int) -> Bool {\n    (__xcmutate.isOn(0) ? (a >=\n 0) : (a > 0))\n}\n" + helper
        #expect(InstrumentationVerifier.verify(original: source, instrumented: shifted, expectedIDs: [0]).lineCountChanged)
        let noHelper = "func f(_ a: Int) -> Bool {\n    (__xcmutate.isOn(0) ? (a >= 0) : (a > 0))\n}\n"
        let result = InstrumentationVerifier.verify(original: source, instrumented: noHelper, expectedIDs: [0])
        #expect(result.helperCountMismatch)
        #expect(!result.isValid)
    }

    @Test func instrumentedOutputParsesForMixedSample() {
        let result = process(MixedSample.source)
        expectValidInstrumentation(result)
        #expect(result.mutants.count > 20)
    }
}

@Suite("差分によるフィルタ")
struct DiffFilterTests {
    let diff = """
    diff --git a/Sources/A.swift b/Sources/A.swift
    index 1111111..2222222 100644
    --- a/Sources/A.swift
    +++ b/Sources/A.swift
    @@ -3 +3 @@ func f() {
    -    a > b
    +    a >= b
    @@ -10,0 +11,2 @@ func g() {
    +    let x = 1
    +    let y = 2
    @@ -20,3 +22,0 @@ func h() {
    -    removed
    diff --git a/Old.swift b/Old.swift
    deleted file mode 100644
    --- a/Old.swift
    +++ /dev/null
    @@ -1,2 +0,0 @@
    -x
    -y
    diff --git a/New.swift b/New.swift
    new file mode 100644
    --- /dev/null
    +++ b/New.swift
    @@ -0,0 +1,4 @@
    +a
    """

    @Test func parsesUnifiedDiff() {
        let parsed = DiffFilter.parseUnifiedDiff(diff)
        #expect(parsed["Sources/A.swift"] == [3...3, 11...12, 22...23])
        #expect(parsed["New.swift"] == [1...4])
        #expect(parsed["Old.swift"] == nil)
    }

    /// The path of a header is split from git's tab separator before its escapes are decoded (#374).
    @Test func headerPathsKeepTabsInsideQuotedNames() {
        #expect(DiffFilter.headerPath("b/plain.swift") == "b/plain.swift")
        #expect(DiffFilter.headerPath("b/two spaces.swift\t") == "b/two spaces.swift")
        #expect(DiffFilter.headerPath(#""b/tab\tname.swift""#) == "b/tab\tname.swift")
        #expect(DiffFilter.headerPath(#""b/tab\t space.swift""# + "\t") == "b/tab\t space.swift")
        #expect(DiffFilter.headerPath(#""b/quote\"d \\ back.swift""# + "\t") == "b/quote\"d \\ back.swift")
        #expect(DiffFilter.headerPath(#""b/\347\224\273.swift""#) == "b/画.swift")
        #expect(DiffFilter.headerPath("/dev/null") == "/dev/null")
        // A prepended letter (U+0600) forms one grapheme with the backslash after it; the escape is still seen
        let prepended = "\"b/x\u{600}\\\"y.swift\"", decoded = "b/x\u{600}\"y.swift"
        #expect(DiffFilter.headerPath(Substring(prepended)) == decoded)
        // Not a quoted name after all (no closing quote): as it is, up to a tab
        #expect(DiffFilter.headerPath("\"b/odd.swift\tx") == "\"b/odd.swift")
        // A name that does not start with a quote is not read as a quoted one, even with a quote inside
        #expect(DiffFilter.headerPath("b/in\"side.swift\t") == "b/in\"side.swift")
        // The first byte after the opening quote is read too: an escaped quote there does not end the name (a name
        // without a prefix, as with `--no-prefix`), and a closing quote there ends it
        #expect(DiffFilter.headerPath(#""\"lead.swift""# + "\t") == "\"lead.swift")
        #expect(DiffFilter.headerPath(#""""# + "\t") == "")
    }

    /// The headers as git 2.55 prints them for such names (`--unified=0`, `core.quotePath=false`).
    @Test func parsesHeadersOfNamesThatGitQuotes() {
        let diff = """
        --- "a/q\\"uote.swift"
        +++ "b/q\\"uote.swift"
        @@ -1 +1 @@
        -x
        +y
        --- a/sp ace.swift\t
        +++ b/sp ace.swift\t
        @@ -1 +1 @@
        -x
        +y
        --- "a/tab\\t sp.swift"\t
        +++ "b/tab\\t sp.swift"\t
        @@ -2 +2 @@
        -x
        +y
        --- "a/tab\\tname.swift"
        +++ "b/tab\\tname.swift"
        @@ -3 +3 @@
        -x
        +y
        --- a/画.swift
        +++ b/画.swift
        @@ -4,0 +5,2 @@
        +y
        +z
        Binary files "a/bin\\tary.swift" and "b/bin\\tary.swift" differ
        """
        #expect(DiffFilter.parseUnifiedDiff(diff) == [
            "q\"uote.swift": [1...1], "sp ace.swift": [1...1], "tab\t sp.swift": [2...2], "tab\tname.swift": [3...3],
            "画.swift": [5...6], "bin\tary.swift": [1...Int.max],
        ])
    }

    @Test func filtersByLines() {
        let source = """
        func f(_ a: Int, _ b: Int) -> Bool {
            let x = a > b
            let y = a < b
            return x && y
        }

        """
        let all = generate(source).mutants
        #expect(all.count == 3)
        #expect(DiffFilter.filter(all, changedLines: [3...3]).map(\.original) == ["<"])
        #expect(DiffFilter.filter(all, changedLines: [1...2, 4...4]).map(\.original) == [">", "&&"])
        #expect(DiffFilter.filter(all, changedLines: []).isEmpty)
    }

    @Test func filtersByBytes() throws {
        let source = "func f(_ a: Int, _ b: Int) -> Bool { a > b && a < b }\n"
        let all = generate(source).mutants
        let lt = try #require(all.first { $0.original == "<" })
        #expect(DiffFilter.filter(all, changedByteRanges: [lt.point]).map(\.original) == ["<"])
        #expect(DiffFilter.filter(all, changedByteRanges: [ByteRange(start: 0, end: 10)]).isEmpty)
    }

    /// 差分の範囲外のミュータントは ID を振らず、埋め込みもしない。
    @Test func processorAppliesChangedLines() {
        let source = "func f(_ a: Int) -> Bool {\n    let x = a > 0\n    return x && a < 9\n}\n"
        let result = process(source, firstID: 7, changedLines: [3...3])
        expectValidInstrumentation(result)
        #expect(result.mutants.map(\.id) == [7, 8])
        #expect(result.mutants.map(\.original) == ["&&", "<"])
        #expect(result.outOfDiffCount == 1)
        #expect(!result.instrumented.contains("a >= 0"))
    }
}

enum MixedSample {
    static let source = """
    import Foundation

    // 日本語のコメント 🎉
    protocol Shape { var area: Double { get } }
    extension Shape { var isLarge: Bool { area > 100 } }
    struct Box<T> { var v: T }
    extension Box: Equatable where T == String {}
    func clamp<T: Comparable>(_ v: T, _ lo: T, _ hi: T) -> T { v < lo ? lo : (v > hi ? hi : v) }
    actor Counter {
        var n = 0
        func bump() -> Bool { n += 1; return n >= 3 }
    }
    @MainActor final class VM {
        var count = 0
        var isReady = false
        func check() -> Bool { count > 0 && !isReady }
        nonisolated func pure(_ x: Int) -> Bool { x != 0 }
    }
    func work(_ items: [Int], _ limit: Int) async throws -> [Int] {
        let filtered = items.filter { $0 > limit }.sorted { $0 < $1 }
        let task = Task { filtered.count >= 2 }
        if await task.value, filtered.allSatisfy({ $0 >= 0 }) {
            return filtered.map { $0 > 1 ? $0 : 0 }
        }
        let ok: Bool
        if limit > 5 { ok = true } else { ok = false }
        return ok ? items : []
    }
    let isDebugBuild = ProcessInfo.processInfo.arguments.count > 2
    struct Config { var isLarge = isDebugBuild == true; static let flag = !isDebugBuild }

    """
}

/// The embedded helper compiles on Linux too: how the C functions are called, the lock and O_APPEND are chosen per
/// platform (built and run there in the swift:6.2 Docker image, see the pull request; this machine compiles only the
/// Darwin branch).
@Suite("The helper on other platforms")
struct PortableHelperTests {
    @Test func theCFunctionsTheLockAndTheAppendFlagArePerPlatform() {
        let helper = Instrumenter.helperSource()
        let darwin = try? #require(helper.range(of: "#if canImport(Darwin)"))
        let other = try? #require(helper.range(of: "#else"))
        let end = try? #require(helper.range(of: "#endif"))
        guard let darwin, let other, let end else { return }
        let apple = String(helper[darwin.upperBound..<other.lowerBound]), linux = String(helper[other.upperBound..<end.lowerBound])
        // Apple platforms: `dlopen` and `dlsym` are the functions declared with `@_silgen_name`; Swift 6.2 stops when a
        // module also uses a function so declared with its C type, as Foundation does with `os_unfair_lock_lock` (#205)
        let declared = apple.components(separatedBy: "@_silgen_name(").dropFirst().map { $0.prefix { $0 != ")" } }
        #expect(declared == ["\"dlopen\"", "\"dlsym\""])
        // in libSystem, not with RTLD_DEFAULT, which finds a function of the same name in the app first
        #expect(apple.contains("Dlopen(\"/usr/lib/libSystem.B.dylib\", 0x11)"))
        #expect(apple.contains("Symbol(\"os_unfair_lock_lock\"") && apple.contains("Symbol(\"os_unfair_lock_unlock\"") && apple.contains("{ 8 }"))
        #expect(linux.contains("@_silgen_name(\"pthread_mutex_lock\")") && linux.contains("@_silgen_name(\"pthread_mutex_unlock\")") && linux.contains("{ 1024 }"))
        // Every C function the helper calls is there for both
        for function in ["getenv", "fopen", "fputs", "fflush", "open", "close", "dup2", "lseek", "write", "pread", "mmap"] {
            #expect(apple.contains("Symbol(\"\(function)\"") && linux.contains("@_silgen_name(\"\(function)\")"), "\(function)")
        }
        // Nothing outside the branches names a function of one platform
        let outside = String(helper[..<darwin.lowerBound]) + String(helper[end.upperBound...])
        #expect(!outside.contains("@_silgen_name") && !outside.contains("os_unfair") && !outside.contains("pthread") && !outside.contains("Open(path, 10)"))
    }

    /// The shape of #205: a mutated file that imports Foundation and calls C functions that the helper calls too, with
    /// their C types. It compiles for macOS and, when the SDK is installed, for the iOS Simulator, whose Foundation
    /// carries `os_unfair_lock_lock` in its compiled module. Swift 6.2 (Xcode 26.0 to 26.3) stopped on the helper that
    /// declared these functions with `@_silgen_name`; later compilers accept both, so on them this guards the shape
    /// rather than reproducing that crash. Not `dlopen` or `dlsym`: the helper still declares those two, and Swift 6.2
    /// stops on a file that calls them, or a module built whole (`-wmo`) that does. Only on macOS: it compiles with
    /// Apple's SDKs.
    #if os(macOS)
    @Test func aMutatedFileThatCallsTheSDKsLocksCompiles() async throws {
        guard xcrunAvailable else { return }
        let result = process("""
        import Foundation
        final class Locks: @unchecked Sendable {
            var mutex = pthread_mutex_t()
            var unfair = os_unfair_lock()
            init() { pthread_mutex_init(&mutex, nil) }
            func both(_ a: Int, _ b: Int) -> Bool {
                pthread_mutex_lock(&mutex); defer { pthread_mutex_unlock(&mutex) }
                os_unfair_lock_lock(&unfair); defer { os_unfair_lock_unlock(&unfair) }
                return a > b && getenv("HOME") != nil && write(2, "", 0) >= 0
            }
        }
        """)
        #expect(!result.mutants.isEmpty)
        try await withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("Locks.swift")
            try result.instrumented.write(to: file, atomically: true, encoding: .utf8)
            var sdks = [("macosx", "arm64-apple-macos14")]
            if runProcess("/usr/bin/xcrun", ["--sdk", "iphonesimulator", "--show-sdk-path"])?.status == 0 {
                sdks.append(("iphonesimulator", "arm64-apple-ios17.0-simulator"))
            }
            // The compiles do not depend on each other: several at a time, each to an object file of its own
            let builds = sdks.flatMap { sdk, target in ["-Onone", "-O"].map { (sdk: sdk, target: target, optimization: $0) } }
            let compiles = await concurrently(builds) { build in
                runProcess("/usr/bin/xcrun", [
                    "-sdk", build.sdk, "swiftc", "-swift-version", "6", build.optimization, "-target", build.target, "-parse-as-library",
                    "-module-name", "Locks", "-c", file.path,
                    "-o", directory.appendingPathComponent("Locks-\(build.sdk)\(build.optimization).o").path,
                ])
            }
            for (build, compile) in zip(builds, compiles) {
                let compile = try #require(compile)
                #expect(compile.status == 0, "\(build.sdk) \(build.optimization): \(compile.output)")
            }
        }
    }
    #endif
}
