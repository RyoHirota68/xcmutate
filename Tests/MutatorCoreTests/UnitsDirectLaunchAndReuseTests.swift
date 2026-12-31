import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

@Suite("Units, processes started by the tool, pausing")
struct UnitsAndDirectLaunchTests {
    // MARK: Units

    static func target(_ name: String, configuration: String?) -> SharedProcess.Target {
        SharedProcess.Target(blueprintName: name, moduleName: name, bundlePath: "/p/\(name).xctest", only: [], skip: [], configurationName: configuration)
    }

    static func setup(_ targets: [SharedProcess.Target], expectedTests: Int) -> SharedProcess.Setup {
        let driver = SharedProcess.Driver(bundle: URL(fileURLWithPath: "/w/Driver.xctest"), library: URL(fileURLWithPath: "/w/libDriver.dylib"), isMacOS: false)
        return SharedProcess.Setup(units: targets.map { SharedProcess.Unit(target: $0, driver: driver) }, originalXctestrun: URL(fileURLWithPath: "/p/a.xctestrun"),
                                   switchCount: 4, expectedTests: expectedTests, launchTimeout: 60, timeoutFactor: 3, timeoutConstant: 30,
                                   placeholders: .init(developerDirectory: "/X/Developer", productsDirectory: "/p", derivedData: "/d"))
    }

    @Test func theTargetsOfEachConfigurationMustAddUpToTheBaseline() {
        // Two configurations, two targets: the result bundle counts each test once, so each configuration has 7
        let setup = Self.setup([Self.target("A", configuration: "ja"), Self.target("B", configuration: "ja"),
                                Self.target("A", configuration: "en"), Self.target("B", configuration: "en")], expectedTests: 7)
        #expect(setup.configurations == [[0, 1], [2, 3]])
        // Nothing can be said while a configuration is incomplete
        #expect(setup.countsAgree([0: 4]))
        #expect(setup.countsAgree([0: 4, 1: 3]))
        #expect(!setup.countsAgree([0: 4, 1: 2]))
        #expect(setup.countsAgree([0: 4, 1: 3, 2: 4]))
        #expect(!setup.countsAgree([0: 4, 1: 3, 2: 4, 3: 4]))
        // No configurations (format version 1): all targets together
        let plain = Self.setup([Self.target("A", configuration: nil), Self.target("B", configuration: nil)], expectedTests: 7)
        #expect(plain.configurations == [[0, 1]])
        #expect(plain.countsAgree([0: 5, 1: 2]))
        #expect(!plain.countsAgree([0: 5, 1: 3]))
    }

    @Test func severalTargetsInSeveralConfigurationsAreUnitsInTheOrderOfTheFile() throws {
        func unit(_ name: String, _ language: String) -> [String: Any] {
            ["BlueprintName": name, "ProductModuleName": name, "TestHostPath": "__TESTROOT__/Debug-iphonesimulator/App.app",
             "TestHostBundleIdentifier": "dev.example.App", "IsAppHostedTestBundle": true,
             "TestBundlePath": "__TESTHOST__/PlugIns/\(name).xctest", "CommandLineArguments": ["-AppleLanguages", "(\(language))"],
             "EnvironmentVariables": ["TERM": "dumb", "DYLD_INSERT_LIBRARIES": "/usr/lib/libRPAC.dylib"],
             "TestingEnvironmentVariables": ["DYLD_INSERT_LIBRARIES": "__TESTHOST__/Frameworks/libXCTestBundleInject.dylib:/usr/lib/libRPAC.dylib",
                                             "DYLD_FRAMEWORK_PATH": "__TESTROOT__/Debug-iphonesimulator:__PLATFORMS__/iPhoneSimulator.platform/Developer/Library/Frameworks"]]
        }
        let plist: [String: Any] = ["TestConfigurations": [["Name": "Japanese", "TestTargets": [unit("ATests", "ja"), unit("BTests", "ja")]],
                                                           ["Name": "English", "TestTargets": [unit("ATests", "en"), unit("BTests", "en")]]]]
        let options = XcodeOptions(container: [], scheme: "App", destination: "id=X", testPlan: nil, extraBuildArguments: [], extraTestArguments: [],
                                   onlyTesting: [], skipTesting: [], buildSettings: [])
        let units = try SharedProcess.units(plist: plist, productsDirectory: "/p", options: options).get()
        #expect(units.map(\.label) == ["Japanese / ATests", "Japanese / BTests", "English / ATests", "English / BTests"])
        #expect(units[2].commandLineArguments == ["-AppleLanguages", "(en)"])
        // The testing environment wins over the plain one
        #expect(units[0].environment["DYLD_INSERT_LIBRARIES"]?.contains("libXCTestBundleInject") == true)
        // The copy of the .xctestrun file for one unit keeps that configuration and that target only
        let session = SharedProcess.sessionPlist(plist, productsDirectory: "/p", target: units[3], driverBundle: "/w/Driver.xctest", environment: [:])
        let configurations = try #require(session["TestConfigurations"] as? [[String: Any]])
        #expect(configurations.map { $0["Name"] as? String } == ["English"])
        #expect((configurations[0]["TestTargets"] as? [[String: Any]])?.map { $0["BlueprintName"] as? String } == ["BTests"])
    }

    // MARK: Starting the host without xcodebuild

    static let placeholders = SharedProcess.Placeholders(developerDirectory: "/X/Contents/Developer", productsDirectory: "/p", derivedData: "/d")
    static let simulatorDriver = SharedProcess.Driver(bundle: URL(fileURLWithPath: "/w/Driver.xctest"), library: URL(fileURLWithPath: "/w/libDriver.dylib"), isMacOS: false)
    static let macDriver = SharedProcess.Driver(bundle: URL(fileURLWithPath: "/w/Driver.xctest"), library: URL(fileURLWithPath: "/w/libDriver.dylib"), isMacOS: true)

    @Test func placeholdersOfTheXctestrunFileAreWrittenOut() {
        let p = Self.placeholders
        #expect(p.expand("__TESTROOT__/Debug:__PLATFORMS__/MacOSX.platform/Developer/usr/lib", host: "") == "/p/Debug:/X/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib")
        #expect(p.expand("__SHAREDFRAMEWORKS__", host: "") == "/X/Contents/SharedFrameworks")
        #expect(p.expand("__DEVELOPERUSRLIB__/libMainThreadChecker.dylib", host: "") == "/X/Contents/Developer/usr/lib/libMainThreadChecker.dylib")
        #expect(p.expand("__TESTHOST__/Frameworks:__DERIVEDDATA__/x", host: "/p/App.app") == "/p/App.app/Frameworks:/d/x")
        #expect(!SharedProcess.Placeholders.hasUnknown("/p/__pycache__/x"))
        #expect(SharedProcess.Placeholders.hasUnknown("__SOMETHINGNEW__/x"))
    }

    @Test func theRuntimeRootOfTheSimulatorIsWrittenOut() throws {
        // As `xcrun simctl list devices -j` and `xcrun simctl list runtimes -j` print them
        let devices = Data(#"""
        {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-26-5": [{"udid": "aaaa-1111", "name": "iPhone 17 Pro"}],
                     "com.apple.CoreSimulator.SimRuntime.iOS-18-6": [{"udid": "BBBB-2222", "name": "iPhone 16"}],
                     "com.apple.CoreSimulator.SimRuntime.watchOS-11-0": [{"udid": "CCCC-3333", "name": "Watch"}]}}
        """#.utf8)
        let runtimes = Data(#"""
        {"runtimes": [{"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-26-5", "runtimeRoot": "/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot"},
                      {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-18-6", "runtimeRoot": "/Runtimes/iOS 18.6.simruntime/Contents/Resources/RuntimeRoot"}]}
        """#.utf8)
        let roots = SharedProcess.Placeholders.simulatorRuntimeRoots(devicesJSON: devices, runtimesJSON: runtimes)
        // A device whose runtime is not listed is left out; UDIDs are compared in upper case
        #expect(roots == ["AAAA-1111": "/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot",
                          "BBBB-2222": "/Runtimes/iOS 18.6.simruntime/Contents/Resources/RuntimeRoot"])
        #expect(SharedProcess.Placeholders.simulatorRuntimeRoots(devicesJSON: Data("x".utf8), runtimesJSON: runtimes).isEmpty)

        var p = Self.placeholders
        p.simulatorRuntimeRoots = roots
        #expect(p.expand("__SIMRUNTIMEROOT__/usr/lib/libMainThreadChecker.dylib", host: "", simulatorUDID: "aaaa-1111")
                == "/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot/usr/lib/libMainThreadChecker.dylib")
        // Without a simulator, or for one that is not known, the placeholder stays (and nothing is started directly)
        #expect(p.expand("__SIMRUNTIMEROOT__/x", host: "") == "__SIMRUNTIMEROOT__/x")
        #expect(p.expand("__SIMRUNTIMEROOT__/x", host: "", simulatorUDID: "DDDD") == "__SIMRUNTIMEROOT__/x")

        // The environment that Xcode 26 writes for an app-hosted bundle built for one simulator
        var unit = Self.target("AppTests", configuration: nil)
        unit.hostPath = "/p/Debug-iphonesimulator/App.app"
        unit.hostBundleIdentifier = "dev.example.App"
        unit.isAppHosted = true
        unit.environment = ["DYLD_INSERT_LIBRARIES": "__TESTHOST__/Frameworks/libXCTestBundleInject.dylib:__SIMRUNTIMEROOT__/usr/lib/libMainThreadChecker.dylib:/usr/lib/libRPAC.dylib"]
        let launch = try SharedProcess.directLaunch(unit: unit, driver: Self.simulatorDriver, simulatorUDID: "AAAA-1111", placeholders: p, session: [:],
                                                    fileExists: { _ in true }).get()
        #expect(launch.environment["SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"]
                == "/w/libDriver.dylib:/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot/usr/lib/libMainThreadChecker.dylib:/usr/lib/libRPAC.dylib")
        let unknown = SharedProcess.directLaunch(unit: unit, driver: Self.simulatorDriver, simulatorUDID: "DDDD", placeholders: p, session: [:])
        guard case let .failure(reason) = unknown else { Issue.record("started a host with a placeholder that is not known"); return }
        #expect(reason.description.contains("__SIMRUNTIMEROOT__"))
        // On macOS the simulator's runtime does not apply
        unit.hostPath = "/p/Debug/App.app"
        guard case let .failure(onMac) = SharedProcess.directLaunch(unit: unit, driver: Self.macDriver, simulatorUDID: "AAAA-1111", placeholders: p, session: [:]) else {
            Issue.record("expanded the runtime root of a simulator for macOS"); return
        }
        #expect(onMac.description.contains("__SIMRUNTIMEROOT__"))
    }

    /// Two workers: the simulator of the run and one created for `--workers`, here on two runtimes.
    @Test func eachWorkerSimulatorGetsTheRuntimeRootOfItsOwnRuntime() throws {
        let root26 = "/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot"
        let root18 = "/Runtimes/iOS 18.6.simruntime/Contents/Resources/RuntimeRoot"
        var asked: [String] = []
        // The lists give the first simulator; the second (created after them, say) answers itself
        let resolved = SharedProcess.Placeholders.resolveSimulatorRuntimeRoots(
            udids: ["aaaa-1111", "BBBB-2222"], lists: { .success(["AAAA-1111": root26]) },
            ask: { udid in asked.append(udid); return udid == "BBBB-2222" ? .success(root18) : .failure(.init("no")) },
            isDirectory: { [root26, root18].contains($0) })
        #expect(resolved.roots == ["AAAA-1111": root26, "BBBB-2222": root18])
        #expect(resolved.unresolved.isEmpty)
        #expect(asked == ["BBBB-2222"])

        var p = Self.placeholders
        p.simulatorRuntimeRoots = resolved.roots
        var unit = Self.target("AppTests", configuration: nil)
        unit.hostPath = "/p/Debug-iphonesimulator/App.app"
        unit.hostBundleIdentifier = "dev.example.App"
        unit.isAppHosted = true
        // As Xcode 26 writes it: XCTest's injection library, the Main Thread Checker in the runtime, and one more library
        unit.environment = ["DYLD_INSERT_LIBRARIES": "__TESTHOST__/Frameworks/libXCTestBundleInject.dylib:__SIMRUNTIMEROOT__/usr/lib/libMainThreadChecker.dylib:/usr/lib/libRPAC.dylib"]
        let present = [root26 + "/usr/lib/libMainThreadChecker.dylib", root18 + "/usr/lib/libMainThreadChecker.dylib"]
        for (udid, root) in [("AAAA-1111", root26), ("BBBB-2222", root18)] {
            let launch = try SharedProcess.directLaunch(unit: unit, driver: Self.simulatorDriver, simulatorUDID: udid, placeholders: p, session: [:],
                                                        fileExists: { present.contains($0) }).get()
            // The driver in place of XCTest's library; the other libraries kept, in their order
            #expect(launch.environment["SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"] == "/w/libDriver.dylib:\(root)/usr/lib/libMainThreadChecker.dylib:/usr/lib/libRPAC.dylib")
            #expect(launch.arguments.contains(udid))
        }

        // A runtime without the library: nothing is started directly, and the reason names the library
        guard case let .failure(missing) = SharedProcess.directLaunch(unit: unit, driver: Self.simulatorDriver, simulatorUDID: "BBBB-2222", placeholders: p,
                                                                      session: [:], fileExists: { $0 == present[0] }) else {
            Issue.record("started a host whose inserted library is missing"); return
        }
        #expect(missing.description.contains(root18 + "/usr/lib/libMainThreadChecker.dylib"))
        #expect(missing.description.contains("BBBB-2222"))
    }

    @Test func aSimulatorWithoutAKnownRuntimeRootIsSaidWithTheReason() throws {
        // The lists could not be read, and the second simulator is not booted
        let resolved = SharedProcess.Placeholders.resolveSimulatorRuntimeRoots(
            udids: ["AAAA-1111", "BBBB-2222"], lists: { .failure(.init("`simctl list devices -j` ended with status 1")) },
            ask: { $0 == "AAAA-1111" ? .success("/Runtimes/A/RuntimeRoot\n") : .failure(.init("`simctl getenv BBBB-2222 SIMULATOR_ROOT` ended with status 149")) },
            isDirectory: { $0 == "/Runtimes/A/RuntimeRoot\n" })
        #expect(resolved.roots == ["AAAA-1111": "/Runtimes/A/RuntimeRoot\n"])
        let reason = try #require(resolved.unresolved["BBBB-2222"])
        #expect(reason.contains("ended with status 1") && reason.contains("status 149"))
        // A root that is not a directory is not taken
        let notThere = SharedProcess.Placeholders.resolveSimulatorRuntimeRoots(
            udids: ["CCCC"], lists: { .success(["CCCC": "/gone"]) }, ask: { _ in .success("relative/path") }, isDirectory: { _ in false })
        #expect(notThere.roots.isEmpty)
        #expect(notThere.unresolved["CCCC"]?.contains("/gone") == true)
        #expect(SharedProcess.Placeholders.resolveSimulatorRuntimeRoots(udids: [], lists: { Issue.record("read the lists"); return .success([:]) },
                                                                         ask: { _ in .failure(.init("")) }, isDirectory: { _ in true }) == ([:], [:]))

        var p = Self.placeholders
        p.simulatorRuntimeRoots = resolved.roots
        p.unresolvedSimulatorRuntimeRoots = resolved.unresolved
        var unit = Self.target("AppTests", configuration: nil)
        unit.hostPath = "/p/Debug-iphonesimulator/App.app"
        unit.hostBundleIdentifier = "dev.example.App"
        unit.isAppHosted = true
        unit.environment = ["DYLD_INSERT_LIBRARIES": "__SIMRUNTIMEROOT__/usr/lib/libMainThreadChecker.dylib:/usr/lib/libRPAC.dylib"]
        guard case let .failure(unknown) = SharedProcess.directLaunch(unit: unit, driver: Self.simulatorDriver, simulatorUDID: "bbbb-2222", placeholders: p,
                                                                      session: [:], fileExists: { _ in true }) else {
            Issue.record("started a host with __SIMRUNTIMEROOT__ left in its environment"); return
        }
        #expect(unknown.description.contains("__SIMRUNTIMEROOT__"))
        #expect(unknown.description.contains("the runtime root of the simulator bbbb-2222 is not known: " + reason))
        // A destination that names no simulator by id says so first
        guard case let .failure(noID) = SharedProcess.directLaunch(unit: unit, driver: Self.simulatorDriver, simulatorUDID: nil, placeholders: p, session: [:]) else {
            Issue.record("started a host without a simulator"); return
        }
        #expect(noID.description == "the destination does not name a simulator by id")
    }

    @Test func anAppOnASimulatorIsLaunchedWithTheDriverLibraryInserted() throws {
        var unit = Self.target("AppTests", configuration: "Japanese")
        unit.hostPath = "/p/Debug-iphonesimulator/App.app"
        unit.hostBundleIdentifier = "dev.example.App"
        unit.isAppHosted = true
        unit.commandLineArguments = ["-AppleLanguages", "(ja)"]
        unit.environment = ["DYLD_INSERT_LIBRARIES": "__TESTHOST__/Frameworks/libXCTestBundleInject.dylib:/sim/libMainThreadChecker.dylib:/usr/lib/libRPAC.dylib",
                            "DYLD_FRAMEWORK_PATH": "__TESTROOT__/Debug-iphonesimulator:__PLATFORMS__/iPhoneSimulator.platform/Developer/Library/Frameworks",
                            "XCInjectBundleInto": "unused"]
        let launch = try SharedProcess.directLaunch(unit: unit, driver: Self.simulatorDriver, simulatorUDID: "UDID", placeholders: Self.placeholders,
                                                    session: ["XCMUTATE_SESSION": "/s/1", "XCMUTATE_ACTIVE": "7"]).get()
        #expect(launch.arguments == ["/usr/bin/xcrun", "simctl", "launch", "--console", "--terminate-running-process", "UDID", "dev.example.App", "-AppleLanguages", "(ja)"])
        // The driver library takes the place of XCTest's injection library; the other inserted libraries stay
        #expect(launch.environment["SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"] == "/w/libDriver.dylib:/sim/libMainThreadChecker.dylib:/usr/lib/libRPAC.dylib")
        #expect(launch.environment["SIMCTL_CHILD_DYLD_FRAMEWORK_PATH"] == "/p/Debug-iphonesimulator:/X/Contents/Developer/Platforms/iPhoneSimulator.platform/Developer/Library/Frameworks")
        #expect(launch.environment["SIMCTL_CHILD_XCMUTATE_ACTIVE"] == "7")
        #expect(launch.environment["SIMCTL_CHILD_XCTestBundlePath"] == "/p/AppTests.xctest")
        #expect(launch.environment["SIMCTL_CHILD_XCTestConfigurationFilePath"] == "/s/1/none.xctestconfiguration")
        // Coverage data of the products must not land in the directory the tool was started in
        #expect(launch.environment["SIMCTL_CHILD_LLVM_PROFILE_FILE"] == "/s/1/host.profraw")
        #expect(launch.environment.keys.allSatisfy { $0.hasPrefix("SIMCTL_CHILD_") })
        #expect(launch.simulatorApp?.bundleIdentifier == "dev.example.App")
        // Without a simulator id, or with a placeholder that is not known, the tool does not start anything itself
        #expect((try? SharedProcess.directLaunch(unit: unit, driver: Self.simulatorDriver, simulatorUDID: nil, placeholders: Self.placeholders, session: [:]).get()) == nil)
        unit.environment["OTHER"] = "__NEWPLACEHOLDER__/x"
        #expect((try? SharedProcess.directLaunch(unit: unit, driver: Self.simulatorDriver, simulatorUDID: "UDID", placeholders: Self.placeholders, session: [:]).get()) == nil)
    }

    @Test func aTestProcessGetsTheEnvironmentThatXcodebuildGivesItNotTheTools() throws {
        var unit = Self.target("LogicTests", configuration: nil)
        unit.hostPath = "__PLATFORMS__/MacOSX.platform/Developer/Library/Xcode/Agents/xctest"
        unit.environment = ["DYLD_LIBRARY_PATH": "__TESTROOT__/Debug", "FROM_SCHEME": "1"]
        let caller = ["CI": "true", "GITHUB_ACTIONS": "true", "HOME": "/home/u", "PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh",
                      "TMPDIR": "/t/", "USER": "u", "__CF_USER_TEXT_ENCODING": "0x1F5:0x1:0xE", "TEST_RUNNER_MODE": "fast", "TEST_RUNNER_": "x"]
        let launch = try SharedProcess.directLaunch(unit: unit, driver: Self.macDriver, simulatorUDID: nil, placeholders: Self.placeholders,
                                                    session: ["XCMUTATE_SESSION": "/s/1"], caller: caller).get()
        // xcodebuild hands a test only these variables of its caller, the developer tools first in PATH, and
        // TEST_RUNNER_<name> as <name>; CI would let a test skip itself where it runs under xcodebuild
        #expect(!launch.inheritsEnvironment)
        #expect(launch.environment["CI"] == nil && launch.environment["GITHUB_ACTIONS"] == nil)
        #expect(launch.environment["PATH"] == "/X/Contents/Developer/usr/bin:/usr/bin:/bin")
        #expect(launch.environment["HOME"] == "/home/u" && launch.environment["TMPDIR"] == "/t/" && launch.environment["USER"] == "u")
        #expect(launch.environment["MODE"] == "fast" && launch.environment["TEST_RUNNER_MODE"] == nil && launch.environment[""] == nil)
        // Only TEST_RUNNER_<name>: no other variable of the caller loses its first characters into the environment
        #expect(SharedProcess.testRunnerVariables(caller: caller) == ["MODE": "fast"])
        #expect(launch.environment["FROM_SCHEME"] == "1" && launch.environment["XCMUTATE_SESSION"] == "/s/1")
        // TEST_RUNNER_<name> wins over the variable of the scheme, as under xcodebuild
        var both = unit
        both.environment["MODE"] = "scheme"
        #expect((try SharedProcess.directLaunch(unit: both, driver: Self.macDriver, simulatorUDID: nil, placeholders: Self.placeholders,
                                                 session: [:], caller: caller).get()).environment["MODE"] == "fast")
        // A host app on macOS is opened by the system: the variables of the user's session, PATH of the system
        let appEnvironment = SharedProcess.inheritedEnvironment(caller: caller.merging(["LOGNAME": "u"]) { $1 }, developerDirectory: "/X/Contents/Developer",
                                                                isMacOS: true, isAppHosted: true, appBundleIdentifier: "dev.example.App")
        #expect(appEnvironment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin" && appEnvironment["LOGNAME"] == "u")
        #expect(appEnvironment["__CFBundleIdentifier"] == "dev.example.App" && appEnvironment["CI"] == nil && appEnvironment["MODE"] == nil)
        // Also when the .xctestrun file does not name the app's identifier
        let withoutIdentifier = SharedProcess.inheritedEnvironment(caller: caller, developerDirectory: "/X/Contents/Developer", isMacOS: true,
                                                                   isAppHosted: true, appBundleIdentifier: nil)
        #expect(withoutIdentifier["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin" && withoutIdentifier["__CFBundleIdentifier"] == nil)
        // A library that TEST_RUNNER_ would insert: xcodebuild starts the host, since how it combines them is not known
        guard case let .failure(dyld) = SharedProcess.directLaunch(unit: unit, driver: Self.macDriver, simulatorUDID: nil, placeholders: Self.placeholders,
                                                                  session: [:], caller: caller.merging(["TEST_RUNNER_DYLD_INSERT_LIBRARIES": "/l.dylib"]) { $1 }) else {
            Issue.record("started with TEST_RUNNER_DYLD_INSERT_LIBRARIES")
            return
        }
        #expect(dyld.description.hasPrefix("TEST_RUNNER_DYLD_INSERT_LIBRARIES is set"))
        // Under --runner swiftpm the baseline ran under swift test, which hands the tests its whole environment as it
        // is: the process inherits the tool's, and TEST_RUNNER_<name> keeps its prefix (CI must reach it there too)
        let swiftpm = try SharedProcess.directLaunch(unit: both, driver: Self.macDriver, simulatorUDID: nil, placeholders: Self.placeholders,
                                                     session: ["XCMUTATE_SESSION": "/s/1"],
                                                     caller: caller.merging(["TEST_RUNNER_DYLD_INSERT_LIBRARIES": "/l.dylib"]) { $1 },
                                                     baselineBySwiftTest: true).get()
        #expect(swiftpm.inheritsEnvironment)
        #expect(swiftpm.environment["MODE"] == "scheme" && swiftpm.environment["HOME"] == nil && swiftpm.environment["PATH"] == nil)
        #expect(swiftpm.environment["XCMUTATE_SESSION"] == "/s/1")
        // On a simulator simctl hands on only the variables named for the process, so simctl itself keeps the tool's
        unit.hostPath = "__PLATFORMS__/iPhoneSimulator.platform/Developer/Library/Xcode/Agents/xctest"
        let onSimulator = try SharedProcess.directLaunch(unit: unit, driver: Self.simulatorDriver, simulatorUDID: "UDID",
                                                         placeholders: Self.placeholders, session: [:], caller: caller).get()
        #expect(onSimulator.inheritsEnvironment)
        #expect(onSimulator.environment["SIMCTL_CHILD_MODE"] == "fast")
        #expect(onSimulator.environment["SIMCTL_CHILD_CI"] == nil && onSimulator.environment["SIMCTL_CHILD_HOME"] == nil)
    }

    @Test func aBundleWithoutAHostAppRunsInTheXctestAgent() throws {
        var unit = Self.target("LogicTests", configuration: nil)
        unit.hostPath = "__PLATFORMS__/MacOSX.platform/Developer/Library/Xcode/Agents/xctest"
        unit.environment = ["DYLD_INSERT_LIBRARIES": "__DEVELOPERUSRLIB__/libMainThreadChecker.dylib", "DYLD_LIBRARY_PATH": "__TESTROOT__/Debug"]
        let mac = try SharedProcess.directLaunch(unit: unit, driver: Self.macDriver, simulatorUDID: nil, placeholders: Self.placeholders,
                                                 session: ["XCMUTATE_SESSION": "/s/1"]).get()
        #expect(mac.arguments == ["/X/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/Xcode/Agents/xctest", "-XCTest",
                                  "XCMutateSharedProcess/testRunMutants", "/w/Driver.xctest"])
        // Nothing of the driver is inserted: the agent loads the bundle
        #expect(mac.environment["DYLD_INSERT_LIBRARIES"] == "/X/Contents/Developer/usr/lib/libMainThreadChecker.dylib")
        #expect(mac.environment["DYLD_LIBRARY_PATH"] == "/p/Debug")
        #expect(mac.environment["XCTestConfigurationFilePath"] == nil)
        #expect(mac.simulatorApp == nil)

        unit.hostPath = "__PLATFORMS__/iPhoneSimulator.platform/Developer/Library/Xcode/Agents/xctest"
        let simulator = try SharedProcess.directLaunch(unit: unit, driver: Self.simulatorDriver, simulatorUDID: "UDID", placeholders: Self.placeholders, session: [:]).get()
        #expect(Array(simulator.arguments.prefix(5)) == ["/usr/bin/xcrun", "simctl", "spawn", "UDID",
                                                         "/X/Contents/Developer/Platforms/iPhoneSimulator.platform/Developer/Library/Xcode/Agents/xctest"])
        #expect(simulator.environment["SIMCTL_CHILD_DYLD_LIBRARY_PATH"] == "/p/Debug")
    }

    @Test func theDriverReportsASingleRun() {
        let passed = SharedProcessTests.events("HELLO 77 1\nSINGLE pass 94 0.21\nDONE\n")
        #expect(passed.processID == 77)
        #expect(passed.single == SharedProcess.Events.End(status: "pass", activations: 0, tests: 94, seconds: 0.21, failed: []))
        #expect(passed.done)
        let failed = SharedProcessTests.events("HELLO 77 1\nSINGLE fail 94 0.21\tA/b()\tC/d()\n")
        #expect(failed.single?.status == "fail")
        #expect(failed.single?.failed == ["A/b()", "C/d()"])
        // A process that ended before the run was reported has no result
        #expect(SharedProcessTests.events("HELLO 77 1\n").single == nil)
    }

    @Test func theDriverSourceHasBothEntryPoints() {
        let source = SharedProcessDriverSource.source
        #expect(source.contains("@_cdecl(\"\(SharedProcessDriverSource.directEntryPoint)\")"))
        #expect(source.contains("func \(SharedProcessDriverSource.testName)()"))
        #expect(source.contains("plan.mode == \"single\""))
    }

    @Test func aConfirmationStartedByTheToolIsJudgedLikeARunAlone() {
        let baseline = BaselineEvidence(testCount: 94, passedTests: 94, skippedTests: 0)
        let summary = TestSummary(result: "Passed", totalTestCount: 94, passedTests: 94, failedTests: 0, skippedTests: 0, expectedFailures: 0, failures: [])
        var observation = MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: 0, timedOut: false, summary: summary, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 3, timeoutSeconds: 30)
        observation.sharedProcess = false
        observation.directLaunch = true
        #expect(Judgement.classify(observation, baseline: baseline).status == .survived)
        // Without the record of the switch being active it is not a survivor
        observation.activated = false
        #expect(Judgement.classify(observation, baseline: baseline).status == .notActivated)
        // Old journals have no such field
        let old = #"{"key":"k","id":1,"attempt":1,"exitStatus":0,"timedOut":false,"activated":true,"durationSeconds":1,"timeoutSeconds":30}"#
        #expect((try? JSONDecoder().decode(MutantObservation.self, from: Data(old.utf8)))?.directLaunch == nil)
    }

    // MARK: --launch-directly

    static func single(_ text: String, ending: SharedProcess.Ending = .done) -> SharedProcess.SessionResult {
        var result = SharedProcess.SessionResult()
        result.events = SharedProcessTests.events(text)
        result.ending = ending
        return result
    }

    @Test func aRunStartedByTheToolGivesAVerdictOnlyWithAllItsEvidence() {
        func fallback(_ result: SharedProcess.SessionResult, activated: Bool = true) -> String? {
            MutantExecutor.directFallback(result, activated: activated, expectedTests: 29)
        }
        // Every test passed, as many as the baseline, with the switch recorded as active: Survived
        #expect(fallback(Self.single("HELLO 1 1\nSINGLE pass 29 0.4\nDONE\n")) == nil)
        // A failing test named by the driver, with the switch recorded as active: Killed
        #expect(fallback(Self.single("HELLO 1 1\nSINGLE fail 3 0.1\tATests/testA()\nDONE\n")) == nil)
        // Without the record of the switch, neither counts
        #expect(fallback(Self.single("HELLO 1 1\nSINGLE pass 29 0.4\nDONE\n"), activated: false) == "not activated")
        #expect(fallback(Self.single("HELLO 1 1\nSINGLE fail 3 0.1\tATests/testA()\nDONE\n"), activated: false) == "not activated")
        // Fewer tests than the baseline ran
        #expect(fallback(Self.single("HELLO 1 1\nSINGLE pass 28 0.4\nDONE\n")) == "test count")
        // A failure that names no test
        #expect(fallback(Self.single("HELLO 1 1\nSINGLE fail 3 0.1\nDONE\n")) == "unclear failure")
        #expect(fallback(Self.single("HELLO 1 1\nSINGLE incomplete 3 0.1\nDONE\n")) == "unclear failure")
        // A host that crashed or hung, or a launch that failed, before the driver reported the run
        #expect(fallback(Self.single("HELLO 1 1\n", ending: .exited)) == "no result")
        #expect(fallback(Self.single("HELLO 1 1\n", ending: .timedOut)) == "timeout")
        var unusable = Self.single("HELLO 1 1\nSINGLE pass 29 0.4\nDONE\n")
        unusable.unusable = "the host app could not be installed"
        #expect(fallback(unusable) == "no result")
        // A report followed by a process that did not end by itself
        #expect(fallback(Self.single("HELLO 1 1\nSINGLE pass 29 0.4\n", ending: .timedOut)) == "timeout")
    }

    @Test func launchingDirectlyIsForOneAppHostedTargetOnASimulator() {
        var hosted = Self.target("ATests", configuration: nil)
        hosted.isAppHosted = true
        func reason(_ targets: [SharedProcess.Target], udid: String? = "U", workers: Int = 1, destinations: Int = 1,
                    runner: TestRunner = .xcodebuild) -> String? {
            RunSession.launchDirectlyUnsupported(targets: targets, simulatorUDID: udid, workers: workers, destinations: destinations, runner: runner)
        }
        #expect(reason([hosted]) == nil)
        #expect(reason([hosted], udid: nil)?.contains("not an iOS simulator") == true)
        #expect(reason([hosted], workers: 2) == nil)
        #expect(reason([hosted], destinations: 2)?.contains("one simulator") == true)
        #expect(reason([hosted], runner: .swiftpm)?.contains("xcodebuild") == true)
        #expect(reason([hosted, Self.target("BTests", configuration: nil)])?.contains("runs 2 test targets") == true)
        #expect(reason([Self.target("ATests", configuration: nil)])?.contains("not hosted by an app") == true)
        var random = hosted
        random.randomOrder = true
        #expect(reason([random])?.contains("random order") == true)
    }

    @Test func consecutiveLaunchLossesBelongToOneWorker() {
        var losses = MutantExecutor.LaunchLosses()
        let decisions = [0, 0, 1, 1, 0].map { losses.shouldDisable(worker: $0, fallback: "timeout") }
        #expect(decisions == [false, false, false, false, true])
        let reset = losses.shouldDisable(worker: 1, fallback: nil)
        let next = losses.shouldDisable(worker: 1, fallback: "no result")
        #expect(!reset && !next)
    }

    /// #529: with shared processes, a run stopped at its first failing test is started by whoever starts the shared
    /// processes, until its worker lost three such runs in a row; then by xcodebuild, whatever starts the shared
    /// processes. With `--launch-directly` the tool always starts it (that worker's own fallback is elsewhere).
    @Test func firstFailureRunsGoToXcodebuildOnlyOnTheWorkerThatLostThem() {
        typealias E = MutantExecutor
        #expect(E.firstFailureLauncher(directOnly: false, sessionLauncher: .direct, byXcodebuild: false) == .direct)
        #expect(E.firstFailureLauncher(directOnly: false, sessionLauncher: .direct, byXcodebuild: true) == .xcodebuild)
        #expect(E.firstFailureLauncher(directOnly: false, sessionLauncher: .xcodebuild, byXcodebuild: false) == .xcodebuild)
        #expect(E.firstFailureLauncher(directOnly: true, sessionLauncher: .xcodebuild, byXcodebuild: true) == .direct)
    }

    /// #529: only a process that the tool started says anything about the destination; one without a result is a
    /// loss (settled later), one with a result breaks the series.
    @Test func onlyFirstFailureRunsInProcessesTheToolStartedCount() {
        #expect(MutantExecutor.firstFailureLoss(launcher: .direct, noResult: true) == true)
        #expect(MutantExecutor.firstFailureLoss(launcher: .direct, noResult: false) == false)
        #expect(MutantExecutor.firstFailureLoss(launcher: .xcodebuild, noResult: true) == nil)
        #expect(MutantExecutor.firstFailureLoss(launcher: .xcodebuild, noResult: false) == nil)
        // Three settled losses in a row on one worker switch it; a run with a result in between starts the count again
        var losses = MutantExecutor.LaunchLosses()
        let series = [true, true, false, true, true, true].map { losses.shouldDisable(worker: 0, fallback: $0 ? "no result" : nil) }
        #expect(series == [false, false, false, false, false, true])
    }

    /// A process started by the tool that ended without a result counts against the destination only when the run
    /// under xcodebuild that follows neither crashes nor hangs: a mutant that hangs everywhere says nothing about it.
    @Test func aLostLaunchCountsOnlyWhenXcodebuildDoesNotCrashOrHangToo() {
        #expect(MutantExecutor.LaunchLosses.isLoss("no result") && MutantExecutor.LaunchLosses.isLoss("timeout"))
        #expect(!MutantExecutor.LaunchLosses.isLoss("test count") && !MutantExecutor.LaunchLosses.isLoss(nil))
        #expect(!MutantExecutor.LaunchLosses.counts(after: .timeout) && !MutantExecutor.LaunchLosses.counts(after: .crash))
        #expect(MutantExecutor.LaunchLosses.counts(after: .killed) && MutantExecutor.LaunchLosses.counts(after: .survived))
        // xcodebuild's host ended unexpectedly too, after a failing test (Killed) or before the switch (RunnerError)
        #expect(!MutantExecutor.LaunchLosses.counts(after: .killed, hostEnded: true) && !MutantExecutor.LaunchLosses.counts(after: .runnerError, hostEnded: true))
    }

    @Test func theStatisticsOfLaunchingDirectlyAddUp() {
        var run = RunDurations.LaunchDirectlyStatistics()
        run.driverSeconds = 2.5
        var phase = RunDurations.LaunchDirectlyStatistics()
        phase.validationSeconds = 1.5
        phase.runs = 3
        phase.runSeconds = 4
        phase.killed = 1
        phase.survived = 1
        phase.fallbacks = ["timeout": 1]
        phase.directControls = 2
        run.merge(phase)
        run.merge(phase)
        #expect(run.driverSeconds == 2.5)
        #expect(run.validationSeconds == 1.5)
        #expect(run.runs == 6 && run.runSeconds == 8 && run.killed == 2 && run.survived == 2 && run.directControls == 4)
        #expect(run.fallbacks == ["timeout": 2])
        #expect(run.unavailable == nil)
        #expect(run.runsByWorker == nil)
        var second = RunDurations.LaunchDirectlyStatistics()
        second.countRun(worker: 0)
        second.countRun(worker: 1)
        second.countRun(worker: 1)
        run.merge(second)
        #expect(run.runsByWorker == ["1": 1, "2": 2])
    }

    /// Reports written before workers could use the option have no `runsByWorker`, and `merge` must still read them.
    @Test func statisticsWithoutRunsByWorkerAreRead() throws {
        let json = #"{"driverSeconds": 2, "runs": 3, "runSeconds": 4, "survived": 1, "killed": 2, "fallbacks": {}, "directControls": 1}"#
        let decoded = try JSONDecoder().decode(RunDurations.LaunchDirectlyStatistics.self, from: Data(json.utf8))
        #expect(decoded.runs == 3 && decoded.runsByWorker == nil)
    }
}

@Suite("Operators: return-case, implicit-return-value, closure-statement-removal")
struct ReturnAndClosureOperatorTests {
    func mutants(_ source: String, _ op: MutationOperator) -> [Mutant] {
        generate(source, options: returnAndClosureOptions).mutants.filter { $0.operator == op }
    }

    // MARK: return-case

    @Test func aCaseWithArgumentsBecomesAnotherValueTheFunctionReturns() {
        let source = """
        func classify(_ x: Int?, _ limit: Int) -> Outcome {
            guard let x else { return .none }
            if x < 0 { return .failure(.invalid) }
            if x > limit { return .value(limit) }
            return .value(x)
        }
        """
        let found = mutants(source, .returnCase).map { "\($0.original) -> \($0.replacement)" }
        // `.value(limit)` and `.value(x)` need a local name, so they are never used as replacements;
        // at most two replacements per return, in order of appearance
        #expect(found == [".failure(.invalid) -> .none",
                          ".value(limit) -> .none", ".value(limit) -> .failure(.invalid)",
                          ".value(x) -> .none", ".value(x) -> .failure(.invalid)"])
    }

    @Test func noReplacementWhenNothingElseIsReturnedOrTheContextIsUnknown() {
        // Only one value is returned
        #expect(mutants("func f(_ e: E) -> R { return .failure(e) }", .returnCase).isEmpty)
        // The other returns need local names
        #expect(mutants("func f(_ a: Int, _ e: E) -> R { if a > 0 { return .ok(a) }; return .failure(e) }", .returnCase).isEmpty)
        // A closure has no declared set of returned values; `.init(…)` is not a case
        #expect(mutants("let f = { (e: E) -> R in if e.bad { return .none }; return .failure(e) }", .returnCase).isEmpty)
        #expect(mutants("func f(_ a: Int) -> R { if a > 0 { return .none }; return .init(a) }", .returnCase).isEmpty)
        // Returns of a nested function belong to that function
        let nested = """
        func outer(_ e: E) -> R {
            func inner() -> Other { return .none }
            _ = inner()
            return .failure(e)
        }
        """
        #expect(mutants(nested, .returnCase).isEmpty)
        // `try` and `await` stay outside the replaced range
        let throwing = mutants("func f(_ a: Int) throws -> R { if a > 0 { return .none }; return try .make(a) }", .returnCase)
        #expect(throwing.map(\.originalExpression) == [".make(a)"])
        #expect(throwing.map(\.replacement) == [".none"])
    }

    // MARK: implicit-return-value

    @Test func theSingleExpressionOfABodyBecomesAValueOfTheDeclaredType() {
        let source = """
        struct S {
            var items: [Int]
            var table: [Int: String]
            var total: Int { items.reduce(0, +) }
            var first: Int? { items.first }
            func names() -> [String] { items.map { String($0) } }
            subscript(index: Int) -> String? { table[index] }
            var doubled: Int {
                get { items.count * 2 }
                set { items = Array(repeating: 0, count: newValue) }
            }
            func lookup() async throws -> String { try await fetch() }
            let pick = { (x: Int) -> Int? in x > 0 ? x : nil }
        }
        """
        let found = mutants(source, .implicitReturnValue).map { "\($0.originalExpression) -> \($0.replacement)" }
        #expect(found == ["items.reduce(0, +) -> 0", "items.first -> nil", "items.map { String($0) } -> []", "table[index] -> nil",
                          "items.count * 2 -> 0", "fetch() -> \"\"", "x > 0 ? x : nil -> nil"])
    }

    @Test func constantsUnknownTypesBoolAndBuildersAreLeftAlone() {
        let source = """
        struct S {
            var title: String { "Settings" }
            var count: Int { 3 }
            var sizes: [Int] { [1, 2, 3] }
            var negative: Int { -1 }
            var isEmpty: Bool { items.isEmpty }
            var model: Model { makeModel() }
            var body: some View { Text(title) }
            @ViewBuilder func row() -> some View { Text(title) }
            func nothing() { work() }
            func two() -> Int { let a = 1; return a }
            var kind: String { if flag { "a" } else { "b" } }
            var same: [Int] { [] }
            let untyped = { x in x + 1 }
        }
        """
        #expect(mutants(source, .implicitReturnValue).isEmpty)
    }

    // MARK: closure-statement-removal

    @Test func callStatementsInClosuresThatAreNotResultBuilders() {
        let source = """
        func run(_ items: [Int], _ queue: DispatchQueue) {
            var result: [Int] = []
            items.forEach { result.append($0) }
            let parser: (Int) -> Int? = { value in
                var sum = 0
                while sum < value {
                    sum += 1
                    result.append(sum)
                }
                if sum == 0 { return nil }
                return sum
            }
            queue.async {
                notify()
            }
            Task {
                await load()
                refresh()
            }
            _ = parser(1)
        }
        """
        let found = mutants(source, .closureStatementRemoval).map(\.original)
        #expect(found == ["result.append($0)", "result.append(sum)", "notify()", "await load()", "refresh()"])
        #expect(mutants(source, .closureStatementRemoval).allSatisfy { $0.isStatement })
    }

    @Test func closuresThatCouldBeResultBuildersOrReturnTheCallAreLeftAlone() {
        let source = """
        func run(_ items: [Int]) {
            // Could be a result builder: nothing in the syntax says otherwise
            VStack {
                header()
                footer()
            }
            configure {
                first()
                second()
            }
            // One statement: it may be the value of the closure
            let mapped = items.map { transform($0) }
            Task { await load() }
            queue.sync { compute() }
            // A nested closure decides for itself
            items.forEach { item in
                Section {
                    row(item)
                    divider()
                }
            }
            // Statements that are never removed stay as they are
            items.forEach { _ in
                print("x")
                lock.unlock()
                fatalError("no")
            }
            _ = mapped
        }
        """
        let result = generate(source, options: returnAndClosureOptions)
        // `Section { … }` is itself a call statement of the `forEach` closure; what is inside it is not touched
        #expect(result.mutants.filter { $0.operator == .closureStatementRemoval }.map { String($0.original.prefix(9)) } == ["Section {"])
        // The last three are candidates with a reason; the rest are not candidates at all
        #expect(result.ignored.filter { $0.operator == .closureStatementRemoval }.map(\.reason) == [.aridCall, .synchronization, .neverReturning])
    }

    @Test func aStatementInAFunctionInsideAClosureBelongsToTheFunction() {
        let source = """
        let handler = { (x: Int) -> Int in
            func helper() { record(x) }
            helper()
            return x
        }
        """
        let all = generate(source, options: GeneratorOptions(operators: [.sideEffectRemoval, .closureStatementRemoval])).mutants
        #expect(all.map { "\($0.operator.rawValue) \($0.original)" } == ["side-effect-removal record(x)", "closure-statement-removal helper()"])
    }

    @Test func theDefaultSetFollowsTheMeasurements() {
        let defaults = GeneratorOptions().operators
        // Off: do not compile too often, or are too often equivalent, or have too little evidence yet
        for op in [MutationOperator.arithmetic, .compoundAssignment, .nilCoalescingDefault, .tryOptionalNil, .conditionRemoval,
                   .returnCase, .implicitReturnValue, .closureStatementRemoval, .collectionMethod, .bitwise, .bitwiseAssignment, .argumentRemoval,
                   .decodeIfPresentNil, .decodeWrongKey, .decodeErrorToNil] {
            #expect(!defaults.contains(op), "\(op.rawValue)")
        }
        #expect(defaults.count == MutationOperator.allCases.count - 15)
        #expect(defaults.contains(.guardRemoval))
        #expect(defaults.contains(.switchCaseRemoval))
        #expect(defaults.contains(.boundary))
    }

    @Test func theNewOperatorsHaveNamesAndAreInstrumentedLikeTheOthers() throws {
        #expect(MutationOperator.returnCase.rawValue == "return-case")
        #expect(MutationOperator.implicitReturnValue.rawValue == "implicit-return-value")
        #expect(MutationOperator.closureStatementRemoval.rawValue == "closure-statement-removal")
        let source = """
        func f(_ xs: [Int]) -> Int? {
            var seen: [Int] = []
            xs.forEach { seen.append($0) }
            return seen.first
        }
        var count: Int { values.count }
        """
        let result = process(options: returnAndClosureOptions, source)
        expectValidInstrumentation(result)
        let closure = try #require(result.mutants.first { $0.operator == .closureStatementRemoval })
        #expect(result.instrumented.contains("xs.forEach { if !\(Instrumenter.switchCall(closure.id)) { seen.append($0) } }"))
        let implicit = try #require(result.mutants.first { $0.operator == .implicitReturnValue })
        #expect(result.instrumented.contains("var count: Int { (\(Instrumenter.switchCall(implicit.id)) ? (0) : (values.count)) }"))
    }
}

@Suite("Reuse of results")
struct ReuseTests {
    static let product = "struct Cart { func total(_ a: Int, _ b: Int) -> Int { a + b } }\n"
    static let cartTests = """
    import XCTest
    @testable import App
    final class CartTests: BaseCase {
        func testTotal() { XCTAssertEqual(Cart().total(1, 2), 3) }
    }
    """
    static let baseCase = "import XCTest\nclass BaseCase: XCTestCase { func testNothing() {} }\n"
    static let priceTests = """
    import Testing
    @testable import App
    @Suite struct PriceTests {
        @Test func rounding() { #expect(true) }
    }
    extension PriceTests {
        @Test func more() { #expect(true) }
    }
    """
    static let helper = "import XCTest\nfunc makeCart() -> Cart { Cart() }\n"

    static func files(_ changes: [String: String?] = [:]) -> [String: String] {
        var files: [String: String] = [
            "App/Cart.swift": product, "AppTests/CartTests.swift": cartTests, "AppTests/BaseCase.swift": baseCase,
            "AppTests/PriceTests.swift": priceTests, "AppTests/Helpers.swift": helper, "AppTests/Fixtures/data.json": "{}",
            "README.md": "x",
        ]
        for (path, text) in changes { files[path] = text }
        return files
    }

    static func state(_ files: [String: String]) -> ReuseState {
        ReuseState.scan(paths: Array(files.keys)) { files[$0].map { Data($0.utf8) } }
    }

    @Test func whatAFileDeclares() {
        let cart = TestDeclarations.scan(source: Self.cartTests)
        #expect(cart.types == ["CartTests": ["BaseCase"]])
        #expect(cart.declaresTests)
        let price = TestDeclarations.scan(source: Self.priceTests)
        #expect(price.types.keys.sorted() == ["PriceTests"])
        #expect(price.declaresTests)
        #expect(!TestDeclarations.scan(source: Self.helper).declaresTests)
        let global = TestDeclarations.scan(source: "import Testing\n@Test func standsAlone() {}\nstruct Outer { struct Inner { @Test func nested() {} } }\n")
        #expect(global.topLevelTests == ["standsAlone"])
        #expect(global.types.keys.sorted() == ["Inner", "Outer"])
    }

    @Test func aDeclarationIsComparedByItsTokens() {
        let a = "func f(_ a: Int) -> Int {\n    // comment\n    return a + 1\n}\nfunc g() {}\n"
        let b = "func f(_ a: Int) -> Int {\n\n        return a   +   1 // other comment\n}\nfunc g() { changed() }\n"
        let c = "func f(_ a: Int) -> Int {\n    return a + 2\n}\n"
        #expect(TestDeclarations.tokenText(source: a, lines: LineSpan(start: 1, end: 4)) == "func f ( _ a : Int ) -> Int { return a + 1 }")
        // Comments, blank lines and spacing do not count; the line span differs with them, the tokens do not
        #expect(TestDeclarations.tokenText(source: a, lines: LineSpan(start: 1, end: 4)) == TestDeclarations.tokenText(source: b, lines: LineSpan(start: 1, end: 4)))
        #expect(TestDeclarations.tokenText(source: a, lines: LineSpan(start: 1, end: 4)) != TestDeclarations.tokenText(source: c, lines: LineSpan(start: 1, end: 3)))
    }

    @Test func testsAreTracedToTheFilesOfTheirTypeAndItsSuperclasses() {
        let state = Self.state(Self.files())
        // The subclass and the file of its superclass
        #expect(state.files(ofTest: "CartTests/testTotal()")?.keys.sorted() == ["AppTests/BaseCase.swift", "AppTests/CartTests.swift"])
        #expect(state.files(ofTest: "PriceTests/rounding()")?.keys.sorted() == ["AppTests/PriceTests.swift"])
        // A type that no test-side file declares, or no type at all: not traceable, so never a reason to reuse
        #expect(state.files(ofTest: "GhostTests/testX()") == nil)
        #expect(state.files(ofTest: "") == nil)
        #expect(state.files(ofTest: "unknownFunction()") == nil)
        // Product files, helpers and resources are not test files
        #expect(state.testFiles.keys.sorted() == ["AppTests/BaseCase.swift", "AppTests/CartTests.swift", "AppTests/PriceTests.swift"])
    }

    @Test func productAndSupportStatesSeeEveryChangeOutsideTheTests() {
        let base = Self.state(Self.files())
        // Editing or adding a file that declares tests changes neither state
        let testsOnly = Self.state(Self.files(["AppTests/PriceTests.swift": Self.priceTests + "\n// more", "AppTests/NewTests.swift": "import XCTest\nfinal class NewTests: XCTestCase { func testA() {} }\n"]))
        #expect(testsOnly.productState == base.productState)
        #expect(testsOnly.supportState == base.supportState)
        // Product code, a README, a project file: the product state
        #expect(Self.state(Self.files(["App/Cart.swift": Self.product + " "])).productState != base.productState)
        #expect(Self.state(Self.files(["README.md": "y"])).productState != base.productState)
        #expect(Self.state(Self.files(["App/New.swift": "let x = 1"])).productState != base.productState)
        // A helper or a resource of the tests: the support state
        #expect(Self.state(Self.files(["AppTests/Helpers.swift": Self.helper + " "])).supportState != base.supportState)
        #expect(Self.state(Self.files(["AppTests/Fixtures/data.json": "[]"])).supportState != base.supportState)
        #expect(Self.state(Self.files(["AppTests/Helpers.swift": Self.helper + " "])).productState == base.productState)
    }

    static func killed(_ key: String, by tests: [String]) -> MutantResult {
        let mutant = Mutant(id: 0, key: key, operator: .arithmetic, file: "App/Cart.swift", enclosingDecl: "Cart.total", region: ByteRange(start: 0, end: 1),
                            point: ByteRange(start: 0, end: 1), start: SourcePosition(line: 1, column: 1), end: SourcePosition(line: 1, column: 2),
                            original: "+", replacement: "-", originalExpression: "a + b", mutatedExpression: "a - b",
                            regionLines: LineSpan(start: 1, end: 1), scope: MutantScope(id: "Cart.total", lines: LineSpan(start: 1, end: 1)), guardOffsets: nil)
        return MutantResult(mutant: mutant, status: .killed, killedBy: tests, durationSeconds: 1, attempts: 1, detail: nil)
    }

    @Test func aKilledMutantIsReusedOnlyWhileNothingItRestsOnChanged() {
        let state = Self.state(Self.files())
        let declarations = ["k1": "d1", "k2": "d2", "k3": "d3"]
        var survived = Self.killed("k3", by: [])
        survived.status = .survived
        let store = Reuse.updated(nil, environment: "env", state: state,
                                  results: [Self.killed("k1", by: ["CartTests/testTotal()"]), Self.killed("k2", by: ["PriceTests/rounding()", "GhostTests/testX()"]), survived],
                                  declarations: declarations, commit: "abc", confirmation: .auto)
        // Killed with at least one traceable test is stored; Survived is not
        #expect(store.entries.keys.sorted() == ["k1", "k2"])
        #expect(store.entries["k2"]?.killers.map(\.test) == ["PriceTests/rounding()"])
        let all: Set<String> = ["CartTests/testTotal()", "PriceTests/rounding()", "PriceTests/more()"]

        func decide(_ files: [String: String], environment: String = "env", declarations: [String: String] = declarations, tests: Set<String>? = all) -> Reuse.Decision {
            Reuse.decide(store: store, environment: environment, state: Self.state(files), declarations: declarations, baselineTests: tests, confirmation: .auto)
        }
        // Nothing changed
        #expect(decide(Self.files()).reusable == ["k1": ["CartTests/testTotal()"], "k2": ["PriceTests/rounding()"]])
        // A test file changed: the mutants killed by its tests are run again, the others are not
        #expect(decide(Self.files(["AppTests/PriceTests.swift": Self.priceTests + "\n"])).reusable.keys.sorted() == ["k1"])
        // The superclass of the killing test changed
        #expect(decide(Self.files(["AppTests/BaseCase.swift": Self.baseCase + "\n"])).reusable.keys.sorted() == ["k2"])
        // A new test file: nothing that was stored depends on it
        #expect(decide(Self.files(["AppTests/NewTests.swift": "import XCTest\nfinal class NewTests: XCTestCase { func testA() {} }\n"])).reusable.count == 2)
        // The killing test no longer runs (deselected, renamed): not reused
        #expect(decide(Self.files(), tests: ["PriceTests/rounding()"]).reusable.keys.sorted() == ["k2"])
        // The declaration around the mutant differs
        #expect(decide(Self.files(), declarations: ["k1": "other", "k2": "d2"]).reusable.keys.sorted() == ["k2"])
        // Whole-store refusals: product code, test helpers, options, an unknown test list, no store
        #expect(decide(Self.files(["App/Cart.swift": Self.product + "// x"])).refusal?.contains("outside the tests") == true)
        #expect(decide(Self.files(["AppTests/Helpers.swift": "import XCTest\n"])).refusal?.contains("declare no tests") == true)
        #expect(decide(Self.files(), environment: "other").refusal != nil)
        #expect(decide(Self.files(), tests: nil).refusal != nil)
        #expect(Reuse.decide(store: nil, environment: "env", state: state, declarations: declarations, baselineTests: all, confirmation: .auto).refusal != nil)
        #expect(decide(Self.files(["App/Cart.swift": Self.product + "// x"])).reusable.isEmpty)
    }

    // Issue #658: a helper written next to other tests. `testBoundary` kills `x >= 0` of `positive` with the value of
    // `sample()`, which the other file declares beside an unrelated test
    static let boundaryTests = """
    import XCTest
    @testable import App
    final class BoundaryTests: XCTestCase {
        func testBoundary() { XCTAssertFalse(positive(sample())) }
    }
    """
    static func fixtureTests(_ helper: String = "func sample() -> Int { 0 }", test: String = "func testUnrelated() { XCTAssertTrue(true) }") -> String {
        "import XCTest\nfinal class FixtureTests: XCTestCase {\n    \(test)\n}\n\(helper)\n"
    }
    static func mixed(_ changes: [String: String?] = [:]) -> [String: String] {
        var changed: [String: String?] = ["AppTests/BoundaryTests.swift": boundaryTests, "AppTests/FixtureTests.swift": fixtureTests()]
        for (path, text) in changes { changed[path] = text }
        return files(changed).compactMapValues { $0 }
    }

    /// A file that declares tests and also something other files can use counts, whole, as shared test code: a
    /// change of its helper can change what a test elsewhere checks (the killing test's own files are unchanged), so
    /// no Killed is taken over and none is carried into the next store. A file with tests and only private helpers
    /// keeps the fast path: a change there runs again only the mutants that its own tests killed.
    @Test func aHelperDeclaredNextToTestsIsSharedTestCode() {
        let state = Self.state(Self.mixed())
        #expect(TestDeclarations.scan(source: Self.fixtureTests()).sharedDeclarations == ["func sample"])
        // Its tests are still indexed
        #expect(state.files(ofTest: "FixtureTests/testUnrelated()")?.keys.sorted() == ["AppTests/FixtureTests.swift"])
        #expect(state.files(ofTest: "BoundaryTests/testBoundary()")?.keys.sorted() == ["AppTests/BoundaryTests.swift"])
        let declarations = ["boundary": "d1", "k2": "d2"]
        let store = Reuse.updated(nil, environment: "env", state: state,
                                  results: [Self.killed("boundary", by: ["BoundaryTests/testBoundary()"]), Self.killed("k2", by: ["PriceTests/rounding()"])],
                                  declarations: declarations, commit: nil, confirmation: .auto)
        #expect(store.supportRule == ReuseState.supportRule)
        let all: Set<String> = ["BoundaryTests/testBoundary()", "FixtureTests/testUnrelated()", "CartTests/testTotal()", "PriceTests/rounding()", "PriceTests/more()"]
        func decide(_ files: [String: String]) -> Reuse.Decision {
            Reuse.decide(store: store, environment: "env", state: Self.state(files), declarations: declarations, baselineTests: all, confirmation: .auto)
        }
        // Unchanged input: taken over
        #expect(decide(Self.mixed()).reusable.keys.sorted() == ["boundary", "k2"])
        // The helper changed, added (a second one) or removed: nothing is taken over
        let shared = "shared test code changed since the earlier run"
        for (what, helper) in [("changed", "func sample() -> Int { -1 }"), ("added", "func sample() -> Int { 0 }\nfunc other() -> Int { 1 }"), ("removed", "")] {
            let changed = Self.mixed(["AppTests/FixtureTests.swift": Self.fixtureTests(helper)])
            let decision = decide(changed)
            #expect(decision.reusable.isEmpty, "\(what)")
            #expect(decision.refusal?.contains(shared) == true, "\(what): \(decision.refusal ?? "")")
            // The store of that run drops the stale entries and keeps only what the run itself killed
            let next = Reuse.updated(store, environment: "env", state: Self.state(changed), results: [Self.killed("k2", by: ["PriceTests/rounding()"])],
                                     declarations: declarations, commit: nil, confirmation: .auto)
            #expect(next.entries.keys.sorted() == ["k2"], "\(what)")
        }
        // A helper added to a file that had only tests
        let before = Self.state(Self.files(["AppTests/BoundaryTests.swift": Self.boundaryTests, "AppTests/FixtureTests.swift": Self.fixtureTests("")]))
        #expect(before.supportState != state.supportState)
        // A test-only edit of the mixed file is a change of the whole file
        #expect(decide(Self.mixed(["AppTests/FixtureTests.swift": Self.fixtureTests(test: "func testUnrelated() { XCTAssertTrue(1 == 1) }")])).reusable.isEmpty)
        // A static helper of a Swift Testing suite is visible to other files
        let suite = "import Testing\n@Suite struct Samples {\n    static func sample() -> Int { 0 }\n    @Test func unrelated() {}\n}\n"
        let suiteChanged = suite.replacingOccurrences(of: "{ 0 }", with: "{ -1 }")
        #expect(Self.state(Self.mixed(["AppTests/FixtureTests.swift": suite])).supportState
                != Self.state(Self.mixed(["AppTests/FixtureTests.swift": suiteChanged])).supportState)
        // A private helper is not: a change of that file runs again only what its own tests killed
        let privateHelper = Self.mixed(["AppTests/FixtureTests.swift": Self.fixtureTests("private func sample() -> Int { 0 }")])
        let privateChanged = Self.mixed(["AppTests/FixtureTests.swift": Self.fixtureTests("private func sample() -> Int { -1 }")])
        #expect(Self.state(privateHelper).supportState == Self.state(privateChanged).supportState)
        #expect(Self.state(privateHelper).supportState == Self.state(Self.files(["AppTests/FixtureTests.swift": Self.fixtureTests("")])).supportState)
        // An unrelated file with tests only: the fast path as before
        #expect(decide(Self.mixed(["AppTests/PriceTests.swift": Self.priceTests + "\n"])).reusable.keys.sorted() == ["boundary"])
        // A resource and the superclass of a killing test: as before
        #expect(decide(Self.mixed(["AppTests/Fixtures/data.json": "[]"])).refusal?.contains(shared) == true)
        let inherited = Reuse.updated(nil, environment: "env", state: state, results: [Self.killed("k1", by: ["CartTests/testTotal()"])],
                                      declarations: ["k1": "d1"], commit: nil, confirmation: .auto)
        #expect(Reuse.decide(store: inherited, environment: "env", state: Self.state(Self.mixed(["AppTests/BaseCase.swift": Self.baseCase + "\n"])),
                             declarations: ["k1": "d1"], baselineTests: all, confirmation: .auto).reusable.isEmpty)
        #expect(Reuse.decide(store: inherited, environment: "env", state: state, declarations: ["k1": "d1"], baselineTests: all,
                             confirmation: .auto).reusable.keys.sorted() == ["k1"])
    }

    /// A store written before the rule of #658 has the support state of the older rule: not one of its entries is
    /// taken over or carried over, and the refusal says why.
    @Test func aStoreOfTheOlderSupportRuleIsNotTakenOver() throws {
        let state = Self.state(Self.mixed())
        let killers = try #require(state.files(ofTest: "BoundaryTests/testBoundary()"))
        let files = String(decoding: try JSONEncoder().encode(killers), as: UTF8.self)
        // The support state as the older rule computed it: the helpers that declare no tests, without the rule marker
        var older = PortableSHA256()
        for path in ["AppTests/Fixtures/data.json", "AppTests/Helpers.swift"] {
            let data = Data((Self.mixed()[path] ?? "").utf8)
            older.update(data: Data(path.utf8))
            older.update(data: Data([0]))
            older.update(data: Data(ReuseState.sha256(data).utf8))
        }
        let olderSupport = older.finalize().map { String(format: "%02x", $0) }.joined()
        #expect(olderSupport != state.supportState)
        let json = """
        {"version": 1, "toolVersion": "\(ToolInfo.version)", "environment": "env", "productState": "\(state.productState)",
         "supportState": "\(olderSupport)", "entries": {"boundary": {"declaration": "d1", "recordedAt": "2026-01-01T00:00:00Z",
         "confirmation": "auto", "killers": [{"test": "BoundaryTests/testBoundary()", "files": \(files)}]}}}
        """
        let legacy = try JSONDecoder().decode(ReuseStore.self, from: Data(json.utf8))
        #expect(legacy.supportRule == nil)
        let decision = Reuse.decide(store: legacy, environment: "env", state: state, declarations: ["boundary": "d1"],
                                    baselineTests: ["BoundaryTests/testBoundary()"], confirmation: .auto)
        #expect(decision.reusable.isEmpty)
        #expect(decision.refusal?.contains("did not count helpers declared in files with tests") == true, "\(decision.refusal ?? "")")
        let next = Reuse.updated(legacy, environment: "env", state: state, results: [], declarations: ["boundary": "d1"], commit: nil, confirmation: .auto)
        #expect(next.entries.isEmpty)
        #expect(next.supportRule == ReuseState.supportRule)

        // Without a file of tests and shared declarations the two rules hash the same files: the rule marker alone
        // keeps such a store from being taken over
        let plain = Self.state(Self.files())
        var olderPlain = PortableSHA256()
        for path in ["AppTests/Fixtures/data.json", "AppTests/Helpers.swift"] {
            olderPlain.update(data: Data(path.utf8))
            olderPlain.update(data: Data([0]))
            olderPlain.update(data: Data(ReuseState.sha256(Data((Self.files()[path] ?? "").utf8)).utf8))
        }
        #expect(olderPlain.finalize().map { String(format: "%02x", $0) }.joined() != plain.supportState)
        // What the rule hashes: its marker and a separator first, then each file (path, separator, content hash), so
        // that another rule gives another support state for the same files
        var current = PortableSHA256()
        current.update(data: Data("support-rule=\(ReuseState.supportRule)".utf8))
        current.update(data: Data([0]))
        for path in ["AppTests/Fixtures/data.json", "AppTests/Helpers.swift"] {
            current.update(data: Data(path.utf8))
            current.update(data: Data([0]))
            current.update(data: Data(ReuseState.sha256(Data((Self.files()[path] ?? "").utf8)).utf8))
        }
        #expect(current.finalize().map { String(format: "%02x", $0) }.joined() == plain.supportState)
        #expect(ReuseState.supportRule == 2)
    }

    @Test func theStoreFollowsTheLatestRun() {
        let state = Self.state(Self.files())
        let declarations = ["k1": "d1", "k2": "d2"]
        let first = Reuse.updated(nil, environment: "env", state: state,
                                  results: [Self.killed("k1", by: ["CartTests/testTotal()"]), Self.killed("k2", by: ["PriceTests/rounding()"])],
                                  declarations: declarations, commit: nil, confirmation: .auto)
        // A later run with other mutants keeps the earlier entries; a mutant that was run again and survived loses its entry
        var nowSurvived = Self.killed("k1", by: [])
        nowSurvived.status = .survived
        var reused = Self.killed("k2", by: ["PriceTests/rounding()"])
        reused.reused = true
        let second = Reuse.updated(first, environment: "env", state: state, results: [nowSurvived, reused, Self.killed("k9", by: ["PriceTests/more()"])],
                                   declarations: ["k1": "d1", "k2": "d2", "k9": "d9"], commit: nil, confirmation: .auto)
        #expect(second.entries.keys.sorted() == ["k2", "k9"])
        #expect(second.entries["k2"] == first.entries["k2"])
        // After a change of product code the earlier entries are gone
        let changed = Self.state(Self.files(["App/Cart.swift": Self.product + "// x"]))
        let third = Reuse.updated(second, environment: "env", state: changed, results: [Self.killed("k9", by: ["PriceTests/more()"])], declarations: ["k9": "d9"], commit: nil, confirmation: .auto)
        #expect(third.entries.keys.sorted() == ["k9"])
        #expect(third.productState == changed.productState)
    }

    static func narrowedKill(_ key: String, by tests: [String], suites: [String]) -> MutantResult {
        var result = killed(key, by: tests)
        result.narrowedOnly = true
        result.selectedTests = suites
        return result
    }

    /// `--confirm-kills full` asks the whole selection about every detection of narrowed tests. A Killed that rested
    /// on the tests that reach the mutant alone is not that evidence: under `full` the mutant is run, while a Killed
    /// of the whole selection is still taken over. Taken over, a result keeps the evidence it had.
    @Test func aNarrowedKillIsNotTakenOverWhenEveryTestMustConfirmIt() {
        let state = Self.state(Self.files())
        let declarations = ["k1": "d1", "k2": "d2"]
        let all: Set<String> = ["CartTests/testTotal()", "PriceTests/rounding()", "PriceTests/more()"]
        let store = Reuse.updated(nil, environment: "env", state: state,
                                  results: [Self.narrowedKill("k1", by: ["CartTests/testTotal()"], suites: ["AppTests/CartTests"]),
                                            Self.killed("k2", by: ["PriceTests/rounding()"])],
                                  declarations: declarations, commit: nil, confirmation: .auto)
        #expect(store.entries["k1"]?.confirmation == .auto)
        #expect(store.entries["k1"]?.narrowedOnly == true)
        #expect(store.entries["k1"]?.selectedTests == ["AppTests/CartTests"])
        #expect(store.entries["k2"]?.narrowedOnly == nil)

        let full = Reuse.decide(store: store, environment: "env", state: state, declarations: declarations, baselineTests: all, confirmation: .full)
        #expect(full.refusal == nil)
        #expect(full.reusable == ["k2": ["PriceTests/rounding()"]])
        #expect(full.unconfirmed == ["k1"])

        let auto = Reuse.decide(store: store, environment: "env", state: state, declarations: declarations, baselineTests: all, confirmation: .auto)
        #expect(auto.reusable.keys.sorted() == ["k1", "k2"])
        #expect(auto.unconfirmed.isEmpty)
        let replayed = Reuse.replay(auto, store: store, mutants: [Self.killed("k1", by: []).mutant, Self.killed("k2", by: []).mutant])
        #expect(replayed.map(\.mutant.key) == ["k1", "k2"])
        #expect(replayed.allSatisfy { $0.status == .killed && $0.reused == true })
        #expect(replayed.map(\.narrowedOnly) == [true, nil])
        #expect(replayed.map(\.selectedTests) == [["AppTests/CartTests"], nil])
        #expect(replayed.map(\.killedBy) == [["CartTests/testTotal()"], ["PriceTests/rounding()"]])
    }

    /// Which mode of the run that stored a Killed satisfies which mode of a later run. An entry without a mode
    /// (written before the mode was recorded) satisfies none.
    @Test func theModeOfAnEntryIsComparedWithTheModeOfTheRun() {
        func entry(_ confirmation: KillConfirmation?, narrowed: Bool = false) -> ReuseStore.Entry {
            ReuseStore.Entry(declaration: "d", killers: [], recordedAt: "", commit: nil, confirmation: confirmation,
                             narrowedOnly: narrowed ? true : nil, selectedTests: narrowed ? ["T/A"] : nil)
        }
        let modes = KillConfirmation.allCases
        func satisfied(_ e: ReuseStore.Entry) -> [KillConfirmation] { modes.filter { e.satisfies($0) } }
        #expect(satisfied(entry(nil)).isEmpty)
        #expect(satisfied(entry(nil, narrowed: true)).isEmpty)
        #expect(Set(satisfied(entry(.auto))) == [.auto, .none, .full])
        #expect(Set(satisfied(entry(.auto, narrowed: true))) == [.auto, .none])
        #expect(Set(satisfied(entry(.all))) == [.all, .auto, .none, .full])
        #expect(Set(satisfied(entry(.all, narrowed: true))) == [.all, .auto, .none])
        #expect(Set(satisfied(entry(.full))) == [.full, .auto, .none])
        // Not made by a run of `full` (its detections of narrowed tests are run against every test); refused all the same
        #expect(Set(satisfied(entry(.full, narrowed: true))) == [.auto, .none])
        #expect(Set(satisfied(entry(KillConfirmation.none))) == [.none])
        #expect(Set(satisfied(entry(KillConfirmation.none, narrowed: true))) == [.none])
        #expect(Set(satisfied(entry(.restore))) == [.restore, .none])
        #expect(Set(satisfied(entry(.restore, narrowed: true))) == [.restore, .none])
    }

    /// A store written before the mode was recorded is read, and none of its entries is taken over; the next run
    /// replaces the entry of every mutant it runs.
    @Test func anEntryWithoutAModeIsNotTakenOver() throws {
        let state = Self.state(Self.files())
        let killers = try #require(state.files(ofTest: "CartTests/testTotal()"))
        let files = String(decoding: try JSONEncoder().encode(killers), as: UTF8.self)
        let json = """
        {"version": 1, "toolVersion": "\(ToolInfo.version)", "environment": "env", "productState": "\(state.productState)",
         "supportState": "\(state.supportState)", "entries": {"k1": {"declaration": "d1", "recordedAt": "2026-01-01T00:00:00Z",
         "killers": [{"test": "CartTests/testTotal()", "files": \(files)}]}}}
        """
        let legacy = try JSONDecoder().decode(ReuseStore.self, from: Data(json.utf8))
        #expect(legacy.entries["k1"]?.confirmation == nil)
        for mode in KillConfirmation.allCases {
            let decision = Reuse.decide(store: legacy, environment: "env", state: state, declarations: ["k1": "d1"],
                                        baselineTests: ["CartTests/testTotal()"], confirmation: mode)
            #expect(decision.refusal == nil && decision.reusable.isEmpty && decision.unconfirmed == ["k1"], "\(mode)")
        }
        let next = Reuse.updated(legacy, environment: "env", state: state, results: [Self.killed("k1", by: ["CartTests/testTotal()"])],
                                 declarations: ["k1": "d1"], commit: nil, confirmation: .full)
        #expect(next.entries["k1"]?.confirmation == .full)
        #expect(Reuse.decide(store: next, environment: "env", state: state, declarations: ["k1": "d1"],
                             baselineTests: ["CartTests/testTotal()"], confirmation: .full).reusable.keys.sorted() == ["k1"])
    }

    /// The entry of a mutant follows its latest run: a narrowed Killed run again under `full` is replaced by what
    /// that run found (no entry for Survived, an entry of `full` for Killed), and an entry of `full` is taken over
    /// by a later run of `full`. Only Killed is stored.
    @Test func anEntryIsReplacedByTheRunThatAskedForMore() {
        let state = Self.state(Self.files())
        let declarations = ["k1": "d1", "k2": "d2"]
        let all: Set<String> = ["CartTests/testTotal()", "PriceTests/rounding()", "PriceTests/more()"]
        let narrowed = Reuse.updated(nil, environment: "env", state: state,
                                     results: [Self.narrowedKill("k1", by: ["CartTests/testTotal()"], suites: ["AppTests/CartTests"]),
                                               Self.narrowedKill("k2", by: ["PriceTests/rounding()"], suites: ["AppTests/PriceTests"])],
                                     declarations: declarations, commit: nil, confirmation: .auto)
        // The run of `full`: k1 passes every test, k2 is confirmed by them
        var survived = Self.killed("k1", by: [])
        survived.status = .survived
        let confirmed = Reuse.updated(narrowed, environment: "env", state: state, results: [survived, Self.killed("k2", by: ["PriceTests/rounding()"])],
                                      declarations: declarations, commit: nil, confirmation: .full)
        #expect(confirmed.entries.keys.sorted() == ["k2"])
        #expect(confirmed.entries["k2"]?.confirmation == .full)
        #expect(confirmed.entries["k2"]?.narrowedOnly == nil)
        for mode in [KillConfirmation.full, .auto] {
            let decision = Reuse.decide(store: confirmed, environment: "env", state: state, declarations: declarations, baselineTests: all, confirmation: mode)
            #expect(decision.reusable == ["k2": ["PriceTests/rounding()"]], "\(mode)")
        }
        // A reused result keeps its entry as it was: the evidence of the run that stored it
        var reused = Self.narrowedKill("k1", by: ["CartTests/testTotal()"], suites: ["AppTests/CartTests"])
        reused.reused = true
        let kept = Reuse.updated(narrowed, environment: "env", state: state, results: [reused], declarations: declarations, commit: nil, confirmation: .none)
        #expect(kept.entries["k1"] == narrowed.entries["k1"])
        // Detections other than Killed, and undetected mutants, are run again
        let others: [MutantStatus] = [.survived, .crash, .timeout, .notReached]
        let results = others.enumerated().map { index, status -> MutantResult in
            var result = Self.killed("s\(index)", by: ["CartTests/testTotal()"])
            result.status = status
            return result
        }
        let none = Reuse.updated(nil, environment: "env", state: state, results: results,
                                 declarations: Dictionary(uniqueKeysWithValues: (0..<others.count).map { ("s\($0)", "d") }), commit: nil, confirmation: .auto)
        #expect(none.entries.isEmpty)
    }

    @Test func theTestsOfABaselineAreListedByIdentifier() {
        let json: [String: Any] = ["testNodes": [["nodeType": "Test Plan", "children": [["nodeType": "Unit test bundle", "name": "AppTests", "children": [
            ["nodeType": "Test Suite", "name": "CartTests", "children": [["nodeType": "Test Case", "nodeIdentifier": "CartTests/testTotal()"]]],
            ["nodeType": "Test Suite", "name": "価格", "children": [["nodeType": "Test Case", "nodeIdentifier": "PriceTests/rounding()", "children": [["nodeType": "Arguments"]]]]],
        ]]]]]]
        #expect(TestCaseList.parse(json) == ["CartTests/testTotal()", "PriceTests/rounding()"])
    }
}
