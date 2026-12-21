# Limitations, what is not verified, and known issues

This page collects in one place what the tool does not do, what has not been tried yet, and the problems that are known. The limits of a single option are described with that option, in [usage.md](usage.md) and [speed.md](speed.md).

## Limitations

- UI tests are not supported. Leave UI test targets out with `--only-testing` or `--skip-testing`.
- On Linux the tool runs only with `--runner swiftpm` (a Swift package, `swift test`), without `--shared-process` and `--select-tests reach`. `xcmutate init` uses SwiftPM there by itself and writes `runner: swiftpm` ([usage.md](usage.md#init)). The release archives for Linux are for x86_64, one for Swift 6.3 and one for 6.4, and each starts only with the Swift runtime of its toolchain's Docker images (`swift:6.3`, `swift:6.4`; [install.md](install.md#on-linux)); elsewhere the tool is built from source. Checked in the `swift:6.3` Docker image (Ubuntu 24.04, aarch64 and x86_64), and in CI in the `swift:6.3` and `swift:6.4` images (x86_64).
- Tests are started through `xcodebuild`, or for a Swift package through `swift test` (`--runner swiftpm`, [usage.md](usage.md#running-the-tests-with-swift-test)), which does not support every option yet. A project built by another build system has to offer a scheme that `xcodebuild` can test.
- With one process per mutant every mutant costs one launch of the test host: about 5 to 8 s on an iOS simulator with an app-hosted test target. Shared processes reduce this, with conditions; a run uses them by default when they are expected to save time (`--shared-process auto`, [speed.md](speed.md)).
- Mutation is syntactic: the tool does not know types. Some mutants do not compile; they are found and removed, at the cost of a rebuild. Some are equivalent; record them with `accept`.
- Files that git ignores, files outside the repository and git submodules are not in the work copy. Create them with `--prepare`.
- `--shared-process` needs tests that pass twice in a row in one process, and no UI test target in the selection. Tests that send the app to the background (by opening another app or a URL) need `xcodebuild` to start the host; the tool switches to it by itself, with a warning.
- Only one run can use a work directory at a time. Without `--work-dir`, a second run of the same repository takes another default directory, which starts without a build; with `--work-dir`, give parallel runs one each.
- Mutants in a macro target of a Swift package (`.macro(...)` in `Package.swift`) take effect only where a test calls the macro implementation in the test process: macro-expansion tests such as `assertMacro` (swift-macro-testing) or `assertMacroExpansion`. The compiler expands the macros of the library and of the tests with a build of the target that it runs as a plugin, in which every mutant is off, so the expanded code under test never changes. A verdict on such a mutant says whether the expansion tests detect the change, not whether the tests of the code that uses the macro would; with no expansion test the mutants are NotReached (also on a simulator destination, where expansion tests usually skip themselves because macros run only on the host platform), and a change whose expansion would not compile is reported by the expansion tests instead of as CompileError. The reports mark these files ([reports.md](reports.md#files-of-macro-targets)). To leave them out, add the target's directory to `exclude` in the config file (`exclude: ["Sources/MyMacros"]`, [configuration.md](configuration.md#which-files-are-mutated)).
- Mutating a whole large app in one go is not practical. Use `--since`, a nightly run, or a sample with `--max-mutants`.

## Not yet verified

Toolchains and platforms:

- Runs were verified with Xcode 27.2 (macOS and an iOS simulator) and with Xcode 26.6 (a Swift package on macOS, and a small iOS app on a simulator, on GitHub-hosted runners). The prebuilt binary is built with Xcode 26.6 and was checked under both. [install.md](install.md#what-you-need) has the details.
- With Xcode 26.6, only a small iOS app (5 mutants) has been run on a simulator.
- Xcode versions older than 26.6 have not been tried.
- macOS versions other than 26 and 27 have not been tried. `Package.swift` declares macOS 14 as the minimum.
- The x86_64 (Intel) half of the universal release binary has only been started under Rosetta (`--version`). It has not run on a project.
- Physical devices, and watchOS, tvOS and visionOS destinations, have not been tried.

Distribution and CI:

- Parts of the GitHub Action. It ran on GitHub with a Swift package and with an iOS app on a simulator, from the release binary and from the sources, on a pull request, with a failing gate, and with a profile (with and without the input `destination`). Not tried on GitHub: `baseline-report`, `package-cache`, `select-tests: impact` on a simulator, and the example workflows as they are written ([ci.md](ci.md#what-has-been-verified)).

Options of 0.15.0:

- `--confirm-kills restore` was checked on the fixture app on an iOS 27.2 simulator (464 of 464 expectations; 14 runs without mutants replaced, none fell back) and on one file of it with one process per mutant. On a large production app it was tried once, on 33 mutants: 9 of 12 runs without mutants replaced, the same verdicts as without it ([speed.md](speed.md#a-large-production-app)). It has not been tried with tests that use the keychain, App Groups or notifications heavily.
- `--select-tests impact` was checked on a small Swift package on macOS (`scripts/verify-impact.sh`) and on three iOS apps on a simulator, the fixture app among them (`scripts/verify-ios-impact.sh`): the same verdicts as a run of all tests, with fewer tests in the baseline ([speed.md](speed.md#--select-tests-impact-on-ios-apps)). It has not been tried with the map of a large app.
- `--stop-when-gate-decided` was checked on Swift packages on macOS and through the action's script, not on GitHub.

Experimental commands:

- `test-scope` and `compare` are experimental. They were checked on small Swift packages on macOS (`scripts/verify-test-scope.sh`), not on an iOS app, and the GitHub Action uses them with the experimental input [`test-only-pull-requests: compare`](ci.md#pull-requests-that-change-only-tests), checked on a Swift package on macOS. A changed test file selects all of its tests, not only the edited ones. With tests that are `@Test` functions outside a type, an impact map cannot narrow the production files ([usage.md](usage.md#pull-requests-that-change-only-tests-test-scope-and-compare-experimental)).

Speed:

- The speed of `--workers` was last measured with an earlier development version. Its verdicts were checked with this version ([speed.md](speed.md)).

## Known issues

- **A test process that ends without a result.** In the checks of this version, a test process started by the tool ended without a result three times in about twenty runs. The cause is unknown. When the tool started the test host itself, the files it keeps for such a process include `launch.txt` ([how-it-works.md](how-it-works.md)): how the process ended, how far the driver got, and what the simulator's log says about the end of the process. When the log gives nothing, `launch.txt` says why: the driver reported no process ID, the log could not be read, or it had no line about that process. The tool repeats such a run, and the verdicts were right each time. If the same mutant loses its process twice in a row, the tool cannot tell that from a real crash and reports a Crash.
- **A Crash reported as a Timeout.** A mutant that crashes the host was reported once as a Timeout. The same mutant was then run 120 more times and was a Crash every time; the cause is unknown. Since then, a crash report that the host writes during a run makes the run a Crash. Since 0.14.0, so does the host's own line `*** Terminating app due to uncaught exception` in the log, when no test started or ended after it: on a busy Mac a run of a large app had neither the restart of `xcodebuild` nor a crash report in time. Only a line that names the host's process ID counts: a process that a test starts can write into the same log (a `Fatal error:` line from such a process was seen there), and Swift's `Fatal error:` line does not name a process. A crash that leaves neither in time would still be a Timeout. Both count as detected.

- **A test process that a library ends with `exit`.** Some libraries end the process when they are used wrongly; an argument parser, for example, calls `exit(1)` when a command type fails its checks. A mutant can make the tests' own types fail them, and `swift test` then exits with status 1 in the middle of the tests, without a signal and without a failed test. In a pilot on an argument parser, 3 of 36 mutants did so. No test is known to have failed, so these mutants are RunnerError, not Killed or Crash. Their detail names the command (`swift test` or `xcodebuild`), what the process printed last (here `Validation failed for …`) and the log. A library that ends the process with `exit(0)` in the middle of a test, as one may after printing its help, gives RunnerError as well. Under `swift test --parallel` SwiftPM records such a test as passed (and one that exits with status 1 as failed), and the tool tells it from a test that ended by XCTest's line that the test ended ([usage.md](usage.md#running-the-tests-with-swift-test)).
- **Crash reports pile up.** Every mutant that crashes the test host leaves a crash report (`.ips`) in `~/Library/Logs/DiagnosticReports`, named after the host (a run of one file of a large app left eight). By default the tool reads them and leaves them in place: the folder belongs to the system and holds reports of other programs. `--remove-crash-reports` moves the reports of hosts that the tool started on a simulator into the run's logs ([usage.md](usage.md)). The reports of hosts that `xcodebuild` started stay, on every simulator, because nothing in them ties them to this run with certainty. `xcodebuild` does not tell the tool the process ID of the host it starts, so what is left is the app, the simulator and the time. Those also fit a run of the same app by Xcode or by another run on that simulator, and moving such a report could take it away from a run that is still looking for it to decide between Crash and Timeout. This holds for the simulators that `--workers` creates too: they are booted and visible while the run goes on, and the tool cannot check that nothing else used them. Matching these reports would need the host to report its process ID in runs under `xcodebuild` as well, which the tool's embedded code does not do. Remove them by hand when no run is going on, for example `rm ~/Library/Logs/DiagnosticReports/<host name>-*.ips`.

[verification.md](verification.md) says what the verdicts are checked against.
