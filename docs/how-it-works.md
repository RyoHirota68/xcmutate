# How it works

[usage.md](usage.md#what-a-run-does) lists the steps of a run. This page explains the design behind them.

## Design goals

[Muter](https://github.com/muter-mutation-testing/muter) is the established mutation testing tool for Swift, and this project learned from its design, its issue tracker and its test data. xcmutate was written with these goals ([comparison.md](comparison.md) compares it with Muter):

- Start from a diff. Every mutant costs seconds, so the normal run covers only the lines changed since a git ref.
- Build once. All mutants are compiled into one build as runtime switches (mutant schemata, the approach Muter also uses), including for app-hosted unit tests on an iOS simulator.
- Do not report what was not measured ([Self-checks](#self-checks)).
- Leave the working tree alone. `run` mutates a copy (APFS clones), so an interrupted run leaves nothing to restore.
- Report unreached code and weak assertions separately. "No test runs this line" and "tests run it but do not notice the change" are different problems.
- Give coding agents a compact JSON report that says, per function, what changed unnoticed and what a test would have to tell apart.

The list states what this tool aims for. It makes no claim about what other tools lack. What is said on this page about Muter comes from reading its source and issue tracker at commit `5c85409` (2026-10-23), and from the notes of its release 17 (2026-11-25).

## One build for all mutants (mutant schemata)

A mutation testing tool that rebuilds the project for every mutant spends most of its time building. xcmutate embeds every mutant into the source as a switch, builds once, and chooses the active mutant at run time through an environment variable.

```swift
// Original
if a > b && !items.isEmpty {

// Instrumented (still one line, so line numbers do not change)
if (__xcmutate.isOn(2) ? ((a > b) || !items.isEmpty) : ((__xcmutate.isOn(1) ? (a >= b) : (a > b)) && (__xcmutate.isOn(3) ? (items.isEmpty) : (!items.isEmpty)))) {
```

A helper is appended to the end of each mutated file (outline):

```swift
// xcmutate: generated helper. Do not edit.
// C functions such as getenv: on Apple platforms looked up once with dlopen/dlsym, on Linux declared with @_silgen_name
nonisolated fileprivate enum __xcmutate {
    static let active: Int = __xcmutateGetenv("XCMUTATE_ACTIVE_<token>").flatMap { Int(String(cString: $0)) } ?? -1   // the token: one per work directory
    static let trace: __xcmutateTrace? = __xcmutateGetenv("XCMUTATE_TRACE_<token>").flatMap { __xcmutateTrace(path: String(cString: $0)) }
    @inline(__always) static func isOn(_ id: Int) -> Bool {
        if let t = trace { t.record(id, active: id == active) }   // reach and activation records, once per id
        return id == active
    }
}
```

Design points, each of which answers a failure seen in practice:

- Mutants are byte ranges, and rewriting is text splicing. Mutants are not matched to SwiftSyntax nodes by identity. Non-ASCII text (Japanese, emoji) does not shift positions.
- Nesting is built from the inside out. A mutated branch is "the original expression with this one mutant's change"; inner switches go only on the original side. Only one mutant is ever active, so this is sufficient.
- Line numbers are preserved. A mutated version of a multi-line expression is flattened to one line (newlines and comments become spaces, statement boundaries get `;`). Compiler diagnostics therefore point at original lines, which is how a mutant that does not compile is identified.
- Operator precedence is resolved with `SwiftOperators` before rewriting, including custom operators declared in other files under the same root. An expression with an operator of unknown precedence is left alone.
- The helper adds no `import`. Adding `import Foundation` clashes with the access level of imports in other files of the module ("ambiguous implicit access level for import"). The few C functions needed (`getenv`, `fopen`, `fputs`, `open`, `dup2`, …) and the lock are called without their headers. On Apple platforms only `dlopen` and `dlsym` are declared with `@_silgen_name`; the other functions, and the lock (`os_unfair_lock`), are looked up with them once in libSystem (not with `RTLD_DEFAULT`, which would take a function of the same name that the app exports) and called through C function pointers. Swift 6.2 (Xcode 26.0 to 26.3) stops when a module declares a C function with `@_silgen_name` under a Swift type and also uses it with its C type: in its own code, through inlinable code of a module it imports, or through the SDK's compiled Foundation, `os` and `Synchronization`, which use `os_unfair_lock_lock` ([#205](https://github.com/RyoHirota68/xcmutate/issues/205)). With Swift 6.2 a mutated file that itself calls `dlopen` or `dlsym`, or a module built whole (`-wmo`) that does, still fails to compile. On Linux the functions are declared with `@_silgen_name` and the lock is a `pthread_mutex`; the two are chosen with `#if canImport(Darwin)`, as is the `O_APPEND` flag, so that instrumented code also compiles there (checked with `swift build` and `swift test` in the `swift:6.2` Docker image).
- The helper is `nonisolated` so that it can be called from any context in targets whose default actor isolation is `MainActor`.
- The bodies of `@inlinable` declarations are compiled into other modules as well, where only public and `@usableFromInline` declarations can be named. A file with mutants in such bodies also gets `@usableFromInline internal enum __xcmutateExported_<token>`, whose `isOn` and `observe` call the file's helper (the token comes from the file's path, so that the files of one module do not clash). The switches in those bodies call it. Its functions are not `@inlinable`: another module that compiles one of the bodies calls into the module that declares it, and so reads the same mutant as the module's own code. `scripts/verify-regressions.sh` checks this with a library, a module that uses it and tests that see the library only through that module, with and without optimization, against copies with each change written into the source. Bodies that exist only in the modules that use them (`@_alwaysEmitIntoClient`, `@export(implementation)`, `@_transparent`, `@backDeployed`) are still left out.
- With every mutant off, the instrumented program behaves like the original. A candidate whose parentheses would cut an optional chain, for instance, is not made. The unit tests check this by compiling and running small programs.
- One expression carries at most 12 switches by default.
- The environment variable is read once per process; after that a switch costs an integer comparison. (With `--shared-process` the active mutant is read from a memory-mapped file at every evaluation instead; see below.)

A macro target of a Swift package is instrumented like any other target, but the compiler runs its own build of it as a plugin when it expands macros, and that process does not see the switches' environment: every mutant is off in the expansions of the code under test. Only a test that calls the macro implementation in the test process (a macro-expansion test) runs a mutant there. The reports mark such files ([reports.md](reports.md#files-of-macro-targets)).

To switch a mutant on for the tests, `run` puts `TEST_RUNNER_XCMUTATE_ACTIVE_<token>=<id>` into the environment of `xcodebuild`. `xcodebuild` strips the `TEST_RUNNER_` prefix and passes the variable to the test process, which for app-hosted unit tests is the host app on the simulator.

### Infection after the verdicts

For an expression mutant whose mutated version can be computed once more without effects (names, member accesses, literals, comparisons, `&&`, `||`, `!`, `?.`, `min` / `max`; no other call, subscript, `!` unwrapping, `try`, `await`, arithmetic or closure, and nothing that the original may skip: not `&&` ↔ `||`), the original side of the switch also hands the mutated version to the helper:

```swift
if (__xcmutate.isOn(1) ? (a >= b) : __xcmutate.observe(a > b, 1, a >= b)) {
```

`observe` is one generic function; it returns the original value. Only when `XCMUTATE_INFECTION_<token>` names a file does it compute the mutated version (an autoclosure) and append to the file whether the two values differ, until they have differed once. Values are compared exactly, not with `==`: `Bool`, integers, floating point by bit pattern, `String` by its UTF-8 bytes, optionals of these; a value of another type marks the mutant as unknown. The record is opened for each line and closed again, so the test process holds no descriptor for it.

`run` sets that variable for one run alone: after every verdict and the final baseline, the tests that reach the observed Survived run once more with every mutant off. A run with the mutant on does what a run without mutants does up to the first evaluation in which the values differ, so "never different" holds for the mutant's run as well: the tests reached the code but never with an input for which the change matters. The reports use this to tell a missing input from a missing assertion ([reports.md](reports.md#why-a-mutant-survived)).

With `--select-tests reach` and xcodebuild, that run also sets the variables of the baseline's per-test trace (a trace file of its own). The helper then sends the test process's standard error into that file from the first switch on, writes `__xcmutate P <pid>` when it does (the helper of each mutated file once), writes no reach records, and writes `__xcmutate I <ID> <pid>` when the values of switch `ID` first differ. The lines of the tests and the marks are in one file in the order in which they happened. `run` names a test as `infectedBy` only for a mark between that test's own start and end lines with nothing of another test in between, and leaves the field out in every other case ([reports.md](reports.md#why-a-mutant-survived)). It records no values.

`observe` needs a copyable value. A mutant whose returned value has a type that cannot be copied, as far as its file shows (a return type that spells `~Copyable` or names, as Swift looks the name up there, a type, an associated type, a type alias or a generic parameter declared `~Copyable` in the file, or `Self` in such a type), is not observed; such a value could not be compared exactly anyway. A noncopyable type that the file does not declare is handled by the rebuild below.

Nothing that decides a verdict depends on it: the baseline, the time limits, the selection of tests and every run of a mutant are made without the comparison. If the build fails where a comparison may be the cause (in the copy of a mutated version, in the branch of an observed mutant, or on the lines or in the declarations of observed mutants), those mutants are built again without it before any of them is taken for a mutant that does not compile, at most twice before all comparisons are left out. A file with the comparisons that does not pass the static check is embedded without them. If the run after the verdicts does not pass, the survivors carry no `infection`. The warning `infectionCheckDropped` names each case.

## Self-checks

A mutation testing tool can fail silently. Muter's issue tracker had reports of runs in which no mutant was applied and every mutant was reported as survived (issues #307 and #321, read on 2026-11-20 at Muter commit `5c85409`; Muter itself was not run to confirm them). The notes of Muter's release 17 (2026-11-25) say that this is fixed: mutants are now inserted after a file is parsed again and in nested blocks, and they turn on in iOS Simulator test hosts (#319, #303); both issues were closed on 2026-11-26. A failure of this kind gives a report that looks like any other. The checks below exist so that this tool reports a problem with itself instead of a wrong result. [verification.md](verification.md) says how the tool as a whole is checked.

| Check | What it catches |
|-------|-----------------|
| Static verification after embedding: one switch per id, no syntax error, the same number of lines | A broken rewrite, before any build |
| Baseline with all mutants off must pass | Tests that fail on their own; an instrumented build that changes behavior |
| Reach record: the baseline records which switches were evaluated | Mutants in code that no test runs (NotReached) are not run and not called survivors of tested code |
| Activation record: each mutant run records that its switch was evaluated *as active* | An environment variable that never arrived. Without the record nothing counts as detected or survived |
| Canary: the first mutant must produce an activation record | A setup in which activation cannot work at all; the run stops instead of producing hundreds of meaningless results |
| Test count equals the baseline's | Runs in which no test or only some tests ran |
| After a run that did not pass: the tests of the next mutant without mutants, before it (`--confirm-kills`); every test of a mutant's run has passed without mutants since the last run that did not pass | A file, a database row or a singleton's contents that a failing run left behind and that would fail the next mutant's tests: reported with the mutant of the run before (`stateLeak`, which also names a test that does not always pass as a possible cause), and not counted as a detection |
| Before a failure of narrowed tests (`--select-tests reach`) counts: the suites of that run by themselves, without mutants, once per combination of suites | A suite that passes in a run of all tests and fails when only it is run, because it needs what another suite leaves in the process. Narrowed to it, a run fails with or without the mutant. The check above did not cover this: after the baseline, which runs every test, each test counted as "has passed without mutants", although none had been run in the narrowed combination. Such suites are named (`dependentTests`) and their mutants are run against all selected tests |
| A mutant's result is written to the journal as one line with every run it rests on, when those runs are its result and not before the checks that decide that | `--resume` taking a run as the verdict although the check that would have overturned it had not been made yet when the earlier run was cut short, or taking the first of two runs (a failure that the run after it did not repeat) without the second |
| With `--confirm-kills full`: a mutant that its narrowed tests detect is run against all selected tests | State that another suite leaves and that hides the mutant's effect in a run of all tests. Without the option such a detection is reported as what it is: detected by the tests that reach the mutant (`narrowedOnly`) |
| Final baseline after the last mutant (or, after a run that did not pass, all selected tests without mutants) | State leaked by a run that passed, state that fails a test which no later mutant ran, flaky tests (`stateLeak`) |
| A lock on the work directory | Two runs that would overwrite each other's work copy and build products |

The records are written by the test process on the simulator appending to a file on the host. Verdict rules are in one pure function (`Judgement.classify`) with table-driven tests; they are summarized in [reports.md](reports.md#how-a-verdict-is-reached).

## What a run costs

`xcodebuild build-for-testing` runs once (with `-IDEBuildingContinueBuildingAfterErrors=YES`, so that the errors of every file and target are collected in one build, and `COMPILER_INDEX_STORE_ENABLE=NO`). It runs again only when mutants that do not compile have to be removed.

With one process per mutant under `xcodebuild` (`--shared-process off`, or when `auto` does not choose shared processes), each mutant is one `xcodebuild test-without-building` with `-parallel-testing-enabled NO`, `-collect-test-diagnostics never` and its own result bundle. Measured on an iOS simulator:

| Per mutant | Fixture (app-hosted unit tests) |
|------------|-------------------:|
| Whole invocation | 5.2 s |
| The tests | 0.2 s |
| Starting `xcodebuild`, writing the result bundle | 1.1 s |
| Installing and launching the host app, attaching the test runner | 3.9 s |

With `--runner swiftpm` the build is `swift build --build-tests`, and each mutant is one `swift test --skip-build`, which on macOS runs the XCTest tests in one process and the Swift Testing tests in another (on Linux XCTest runs with `--parallel`, one process per test) ([usage.md](usage.md#running-the-tests-with-swift-test)).

So the time per mutant is dominated by a fixed cost per test process. That is why the tool is built around running few mutants (the lines of a diff) rather than all of them. Two options attack the fixed cost: `--shared-process` incurs it once for many mutants (and starts the test host without `xcodebuild`), and `--workers` spreads it over several destinations ([speed.md](speed.md)). `--reuse` avoids running at all the mutants whose Killed from an earlier run still holds ([usage.md](usage.md#reusing-results)).

## Several mutants in one process (`--shared-process`)

One process per mutant (`--shared-process off`) gives every mutant a clean process, which is simple to trust and costs a launch each time. In a shared process the launch is paid once. By default (`--shared-process auto`) a run uses shared processes when the baseline's times say that they save time for the number of mutants:

- The switch. When `XCMUTATE_SHARED` names a file, the helper maps it into memory. Cell 0 holds the active mutant, and `isOn` compares against it at every evaluation, so the mutant can change while the process runs. The helper also counts in the file how often each switch was evaluated and how often it was evaluated as active; these counts replace the record file.
- The driver. The tool compiles a small driver of its own and starts the test host with it. The driver loads the project's own test bundle into the process and runs its tests itself: XCTest classes through `XCTestSuite(forBundlePath:)` and `XCTestCase.run()`, Swift Testing through its ABI entry point (`swt_abiv0_getEntryPoint`, looked up at run time). It writes one line per event to a file that the tool follows; the tool stops the host when the driver is done, when a run takes too long, or when the process dies.
- The principal class. XCTest creates one instance of the class that a test bundle names as `NSPrincipalClass` in its `Info.plist` when it loads the bundle; test targets use it for set-up that happens once. The driver loads the bundle itself, so it creates that instance too.
- Starting the host. There are two ways, with the same driver source.
  - Under `xcodebuild`, the driver is a test bundle with one XCTest test, named in a copy of the `.xctestrun` file with the same test host.
  - Without `xcodebuild` (the default), the tool starts the host itself. When the tests have no host app, it starts the `xctest` agent with the driver bundle. Otherwise it starts the app (`simctl launch` on a simulator) with the driver inserted as a dynamic library through `DYLD_INSERT_LIBRARIES`. The library's initializer waits for the app to finish launching, which is when XCTest would start the tests, and runs the session from the main run loop. The process gets the environment and arguments of the `.xctestrun` entry.
  - The first process started by the tool must pass the tests without mutants in the baseline's number. Otherwise `xcodebuild` starts everything, and what the failed process left (its output, the command and environment, the tests that had started) is kept under `logs/direct-launch-…` in the work directory (`direct-launch-<n>` for a shared process, `direct-launch-control-w<worker>`, `-confirm-<mutant>-<unit>` and `-first-failure-<mutant>` for the other processes).
- Units. A shared process serves one unit-test target in one test-plan configuration. With several, a mutant goes through each and is settled when all have judged it; the counts of the first run without mutants in the targets of each configuration must add up to the baseline's.
  - A unit that finds the switch evaluated before the tests or unequally often (below) does not run the mutant, and says nothing for or against a detection elsewhere. The other units still run it. If one of them detects it, with the same evidence as any Killed from a shared process, that is the verdict; the detail names the units that did not run it and why. If none detects it, or one of them crashes, hangs or gives an unclear result, the mutant runs by itself against all selected tests, as it would have without the other units. A survivor is therefore never taken from the units that did run it (`Fixtures/Regression/UnevenInOneTarget`, in either order of the targets). When shared processes are paused before the other units have run such a mutant, it goes to the end of the queue for later shared processes; if it is run alone while they are paused, that run is against all selected tests.
- What is taken from a shared process.
  - Killed: the tests failed while the switch was evaluated as active, directly after the same tests had passed without mutants, and passed again right afterwards without the mutant.
  - A failing run that came after another mutant's passing run does not count by itself, because that mutant may have left something in the process (such as a singleton that its `tearDown` no longer empties). The driver runs the tests without mutants, then the mutant again, and only a second failure is Killed. The same holds after a failing mutant with other tests, because the driver's run without mutants after it ran those other tests. The tool therefore sends the mutants of a process that run the same tests one after another: a detected mutant's run without mutants is then also the passing run that the next mutant starts from.
  - A mutant whose tests passed is run once more in a new process that the tool starts, with the mutant switched on through the environment from the start, as in a run under `xcodebuild`. Only one answer is taken from that process: the tests passed, in the expected number, and the switch was recorded as active. That means Survived.
  - Everything else is decided by a run under `xcodebuild`, as with one process per mutant: mutants whose switch was evaluated before the tests started or a different number of times in two runs without mutants (with several units: unless another unit detects them, as described under Units), crashes, hangs, runs with an unexpected test count, and whatever did not pass in the new process. One exception: a mutant that runs by itself against all selected tests runs first in a process with the driver and the mutant on from the start, stopped at its first failing test. Up to that test the run is the run of all tests in the driver's order (the order that the first run without mutants of the shared process passed), so a failure there, with the switch evaluated as active, is the same evidence as a failure in a run to the end. A pass of every test is a Survived. Only these two answers are taken; anything else is run under `xcodebuild` to the end. With several unit-test targets of one configuration, each target runs in a process of its own, one after another in the order `xcodebuild` runs them, as a run of all tests under `xcodebuild` runs each target in its own process: the first target whose tests fail with the switch evaluated in that target's process stops the run, and a Survived needs every target passed with its count. Not with tests in random order, where the driver's order would not be the order of a run of all tests.
- The gate. Before any mutant the driver runs the tests twice without mutants. The two runs have different jobs:
  - The first run is of the whole selection. It must pass with the number of tests that `xcodebuild` ran in the baseline, which is what proves that the driver selects the same tests as `xcodebuild` would. It also leaves in the process what every suite leaves there, as in a run of all tests: a suite outside the mutants' suites that hides a mutant's effect has run before any mutant, as it would in a run of all tests (`Fixtures/Regression/HiddenByOtherSuite` keeps its verdict).
  - The second run shows how often each switch is evaluated in a run after the first. With `--select-tests reach`, when no mutants wait for a later shared process, it runs only the suites of the process's mutants and must pass with their number of tests in the baseline. Otherwise, and with `--no-narrow-gate`, it is of the whole selection again: later processes take the classes of the switches from this one, and a switch outside this process's suites would look evaluated unequally often and run alone (slower, not another verdict). A switch is evaluated only in the suites that reach it, and those are in the second run, so comparing the two runs still shows code that runs once per process: it runs in the first run and not in the second. When a suite outside the mutants' suites changes how often a switch is evaluated (it switches on a cache, for instance), the counts differ and the mutant goes to a separate process: slower, never a different verdict (`Fixtures/Regression/OnceOutsideGate`).
  - The driver then writes down, for every switch, whether it was evaluated before the tests started, unequally often in the two runs, or equally often. After the second run, only the tests of a mutant among the suites it ran count as "just passed without mutants".
- Later processes of a unit. After a crash or a hang a new process is needed. It does not make the two runs again (with 1,200 tests they are a minute and a half each time): the tool takes the classes of the switches from the first process of the unit on that destination, sends only mutants that were evaluated equally often, and the driver runs the tests of its first mutant once without mutants before it. That run is what shows that this process works and that the destination holds nothing that fails those tests; if it fails, the process stops, and the same tests are run without mutants in a separate process before the next one (which is where state on the destination is reported). The check for evaluation before the tests start is made in every process, because it costs nothing.
- A run that does not end. The tool reads the shared region when a run is out of time: which mutant is on, and how often its switch was evaluated as active. If the mutant was on and evaluated, and the driver had said at the start of the run that the same tests had just passed without mutants in this process (or all selected tests had), the mutant is a Timeout: nothing but the mutant stands between a run that ended and one that did not, and a separate process could only wait again. Like every Timeout, it is run once more alone at the end, and that run decides ([usage.md](usage.md#timeouts)). Otherwise the mutant is put first in the next process, where the run before it is one without mutants. The limit of a run of narrowed tests comes from the time those tests took in the baseline ([usage.md](usage.md#timeouts)).
- Chunks. A shared process gets at most 25 mutants (with several workers, fewer when an equal share of each worker is smaller). Before each next chunk, the survivors of earlier ones that wait for their confirmation in a new process, and the survivors of narrowed tests that wait for their run against all selected tests, are run. A survivor therefore gets its verdict during the run, not only after the last shared process, and a run cut short by `--time-limit` has more of them. The confirmations are the same runs as before; only their place in the order changed.
- Pausing. A crash or a hang costs the shared process. Each unit keeps its own count: when, over its last twelve kills and lost processes, three or more were lost and losses outnumber kills, that unit runs no shared processes until the balance has turned. A kill counts for the unit whose tests failed, when they fail; a lost process for the unit that lost it, at once. The other units go on. A mutant that the paused unit's tests reach is Killed when another unit detects it (the detail says that the unit was paused and did not run it), and that detection counts as a kill for the paused unit, since it saved a run alone; otherwise the mutant runs alone, one at a time, and those runs count as well (Killed as a kill, Crash and Timeout as a loss). The unit shares again when its count has turned. When every unit is paused, or the paused unit has not yet shown how many tests it runs, the next mutants run alone until the balance has turned, as with one unit.

What remains a risk is a mutant that is killed only because of state that an earlier mutant left behind and that does not make the tests fail without a mutant, but does with this mutant (adversarial tests of the tool showed the simpler case, state that fails a test by itself and is cleared by the failing run, with ordinary tests; that case is now caught by the second run). No such case was found in the comparisons made so far: the same verdict for every mutant on the fixture and on Muter's sample projects, and on a production app every mutant detected, or not, in both modes. That is not proof that it cannot happen. `--shared-process off` gives every mutant a process of its own.

### Hosts started by the tool

The tool starts the test host itself for shared processes, for the new process that confirms a survivor, and, with `--launch-directly` (experimental, [usage.md](usage.md#--launch-directly-experimental)), for each mutant's own run. A host that the tool starts has no test session of Xcode, and some of XCTest asks for one:

| In your tests | In a host started by the tool |
|---|---|
| `XCTContext.runActivity` | Works. The driver sets up the test configuration that XCTest asks for, through classes of XCTest that are not public (`XCTestConfiguration`). With an Xcode where they are missing, the process ends, the tool goes back to `xcodebuild`, and the warning names this cause |
| `XCTAttachment` (`add(_:)`), `XCTExpectFailure`, `measure` | Work (tried on the fixture with Xcode 27.2). Attachments and measurements are not kept |
| UI testing (`XCUIApplication`) | Not supported; leave UI test targets out |
| A test that sends the app to the background (it opens another app or a URL) | The host is suspended there. With a background task in progress (a network request, for instance), the system ends it after about 30 seconds with the code `0x2182bad2`. Under `xcodebuild` the host keeps running: Xcode's test service holds an assertion for it that keeps it from being suspended, and an app cannot take that assertion itself (it needs an entitlement). The driver writes down when the app goes to the background and which test was running; a process that ends there makes the tool go back to `xcodebuild`, and the warning names the test |
| Anything else that needs the session | Not known. The control run decides |

The host gets the environment that a test process gets under `xcodebuild`, not the tool's own. From the tool's environment, the `xctest` agent (tests without a host app on macOS) gets only `HOME`, `PATH` (with `<developer directory>/usr/bin` first), `SHELL`, `TMPDIR`, `USER` and `__CF_USER_TEXT_ENCODING`. A host app on macOS, which the system opens with the variables of the user's session, gets `HOME`, `LOGNAME`, `SHELL`, `SSH_AUTH_SOCK`, `TMPDIR`, `USER` and `__CF_USER_TEXT_ENCODING`, `PATH` set to `/usr/bin:/bin:/usr/sbin:/sbin`, and `__CFBundleIdentifier`. On a simulator, `simctl` hands on only what the tool names. A variable such as `CI`, which `xcodebuild` does not hand to the tests, therefore does not reach them in a process that the tool starts either: a test that skips itself when `CI` is set runs in both, as in the baseline. Then the host gets the environment that the `.xctestrun` file holds for the test target, with Xcode's placeholders written out (`__TESTHOST__`, `__TESTROOT__`, `__PLATFORMS__` and the like). Last, each variable `TEST_RUNNER_<name>` of the tool's environment is set as `<name>`, over the same variable of the scheme or the test plan, as `xcodebuild` does. When a variable `TEST_RUNNER_DYLD_<name>` is set, `xcodebuild` starts the host, because how it combines such a library with those of the scheme has not been measured. Under `--runner swiftpm` the baseline runs under `swift test`, which hands the tests its whole environment as it is (a `TEST_RUNNER_` variable keeps its prefix there): a host that the tool starts then gets the tool's environment as it is too, with the variables of the `.xctestrun` file. Xcode 26, when it builds for one simulator, inserts the Main Thread Checker as `__SIMRUNTIMEROOT__/usr/lib/libMainThreadChecker.dylib`; the tool writes out the root of the runtime of the simulator that the host runs on, for the simulator of each worker (`--workers`, more than one `--destination`). The root comes from `runtimeRoot` in `xcrun simctl list runtimes -j`, or, when the lists do not give one, from the booted simulator itself (`xcrun simctl getenv <udid> SIMULATOR_ROOT`). Xcode 27 writes the path itself. A placeholder that the tool does not know, a runtime root that neither gives, or a library under that root that is not there keeps the tool from starting the host: `xcodebuild` starts it instead, with the warning `directLaunchUnavailable`, which says why.

When the tool could not start your host, the warning says whether the process ended or ran out of time, which test had started last, and why the host stopped, as far as its output says: the reason that `xctest` gives for a test target without a host app (it then writes its arguments and its environment, which are left out), the dynamic loader's message, or an uncaught exception; otherwise the last lines the host wrote. The files are kept in `<work-dir>/logs/direct-launch-…/` (the warning names the directory):

| File | Content |
|---|---|
| `host.log` | Standard output and standard error of the host |
| `launch.txt` | The command, the environment (names of all variables; values only of those of the tool, of XCTest and of the dynamic loader), how the process ended, when the app went to the background or back to the front, the simulator's log lines about the process (its visibility, and runningboardd's reason for ending it) or why there are none, and the crash reports written for the host |
| `events.log` | What the driver reported (`HELLO`: it started; `CONTROL 1`: the first run without mutants ended; `NOTE background` / `NOTE foreground`: the app went out of the front or back, with the time and the test that had started last) |
| `tests.log` | The tests that started during the runs without mutants, in order. The last line is the test that was running when the process ended or stopped |

### Why survivors are run again

A process that has already run the tests can hold state that hides a mutant. `--trust-shared-survivors` skips the run in a new process, and then reports as Survived a mutant that a clean process kills, in two situations. In the first, a value cached by an earlier run of the tests is read instead of being computed again with the mutant on. In the second, the switch is evaluated in every run of the tests, but only the first result is stored:

```swift
func configure(limit: Int) {
    if !configured { self.limit = limit > 0 ? limit : 10; configured = true }   // the mutant changes a value that is no longer stored
}
```

In a new process the mutated value is the one that is stored, and a test fails. The second run costs about a tenth of a second without a host app and one to three seconds with one, so there is little to gain from the option.

## Driving an instrumented build by hand

Useful when debugging the tool or a surprising verdict:

```bash
xcmutate instrument --in-place --manifest mutants.json Sources/*.swift     # on a copy of the project
xcodebuild build-for-testing -scheme App -destination 'generic/platform=iOS Simulator' -derivedDataPath <dir>
XCTESTRUN=$(ls <dir>/Build/Products/*.xctestrun)

# All mutants off
xcodebuild test-without-building -xctestrun "$XCTESTRUN" -destination 'id=<UDID>' -collect-test-diagnostics never
# Mutant 5 on
TEST_RUNNER_XCMUTATE_ACTIVE=5 xcodebuild test-without-building -xctestrun "$XCTESTRUN" \
  -destination 'id=<UDID>' -collect-test-diagnostics never -only-testing:AppTests
```

Without `-collect-test-diagnostics never`, a failing test makes `xcodebuild` wait a long time while it gathers diagnostics.
