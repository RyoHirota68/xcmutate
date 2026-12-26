import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `since: null` in the config file asks for a base: `init` writes it into the `pr` profile when it finds no default
/// branch, and the expansion of the file records it (`RunProfile.Expansion.requiredBase`) instead of turning it into
/// an option, so that `run` and `plan` ask for `--since` instead of mutating every file.
@Suite struct RequiredBaseTests {
    private func recommendation(defaultBranch: String?) -> ProjectSetup.Recommendation {
        var facts = InitAndTimingTests.facts()
        facts.defaultBranch = defaultBranch
        return ProjectSetup.recommend(facts: facts, plain: InitAndTimingTests.trial(seconds: 140), fast: InitAndTimingTests.trial(seconds: 100, startup: 20),
                                      fastOptions: InitAndTimingTests.fastOptions)
    }

    @Test func initWritesANullBaseWhenItFindsNoDefaultBranchAndTheBranchWhenItDoes() throws {
        let unknown = recommendation(defaultBranch: nil)
        #expect(unknown.profiles["pr"]?["since"] is NSNull)
        #expect(unknown.profiles["nightly"]?["since"] == nil)
        #expect(unknown.reasons.contains { $0.hasPrefix("pr.since: no default branch was found") && $0.contains("plan --profile pr --since <branch>") })
        let known = recommendation(defaultBranch: "origin/main")
        #expect(known.profiles["pr"]?["since"] as? String == "origin/main")
        #expect(known.reasons.contains("pr.since: the lines changed since the default branch; for a pull request with another base, give --since <base> to run"))
    }

    @Test func theNullBaseReadsBackFromYAMLAndJSON() throws {
        let recommendation = recommendation(defaultBranch: nil)
        let yaml = ProjectSetup.yamlDocument(recommendation, existingText: nil, carried: [:])
        #expect(yaml.contains("\n    since: null\n"))
        #expect(yaml.contains("# no default branch was found"))
        let read = try #require(try ConfigFile.yamlValue(yaml) as? [String: Any])
        #expect(ProjectSetup.sameValue(read["profiles"]!, ProjectSetup.withoutExplanations(recommendation.profiles)))
        #expect(((read["profiles"] as? [String: Any])?["pr"] as? [String: Any])?["since"] is NSNull)

        try withTemporaryDirectory { directory in
            for (name, text) in [("xcmutate.yml", yaml), ("config.json", ProjectSetup.json(ProjectSetup.withoutExplanations(["run": recommendation.run, "profiles": recommendation.profiles]) as! [String: Any]))] {
                let file = directory.appendingPathComponent(name)
                try text.write(to: file, atomically: true, encoding: .utf8)
                let pr = try RunProfile.expand(configAt: file, profile: "pr", given: ["run"])
                #expect(pr.requiredBase == "profile pr", "\(name)")
                #expect(!pr.arguments.contains("--since") && pr.values["since"] == nil && pr.sources["since"] == nil, "\(name)")
                let message = try #require(RunProfile.requiredBaseMessage(pr, command: "run"))
                #expect(message.contains("`profiles.pr` in \(name) is null") && message.contains("run --profile pr --since origin/<branch>"))
                #expect(message.contains(name.hasSuffix(".json") ? "\"since\": \"origin/<branch>\"" : "since: origin/<branch>"))
                #expect(message.contains("run without --profile pr, or name the files"))
                // A base on the command line answers it: the key counts as replaced, as any other one
                let given = try RunProfile.expand(configAt: file, profile: "pr", given: ["run", "--since", "origin/develop"])
                #expect(given.requiredBase == nil && given.overridden.contains("since"))
                #expect(RunProfile.requiredBaseMessage(given, command: "run") == nil)
                // The other profile and the common options do not ask for a base
                #expect(try RunProfile.expand(configAt: file, profile: "nightly", given: ["run"]).requiredBase == nil)
                #expect(try RunProfile.expand(configAt: file, profile: nil, given: ["run"]).requiredBase == nil)
            }
        }
    }

    @Test func aProfileWithoutSinceAndAStringSinceKeepTheirMeaning() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("xcmutate.yml")
            try """
            run:
              scheme: App
            profiles:
              pr:
                selectTests: reach
              based:
                since: origin/develop
            """.write(to: file, atomically: true, encoding: .utf8)
            let bare = try RunProfile.expand(configAt: file, profile: "pr", given: ["run"])
            #expect(bare.requiredBase == nil && !bare.arguments.contains("--since"))
            let based = try RunProfile.expand(configAt: file, profile: "based", given: ["run"])
            #expect(based.requiredBase == nil && based.arguments.contains("origin/develop"))
            // Another value that is not a string is still refused
            try "profiles:\n  pr:\n    since: 12\n".write(to: file, atomically: true, encoding: .utf8)
            #expect(throws: RunProfile.Failure.self) { try RunProfile.expand(configAt: file, profile: "pr", given: ["run"]) }
        }
    }

    /// The common `run` options can ask for a base too; `--retry-unresolved` leaves their `since` out, as before.
    @Test func aNullBaseInTheCommonOptionsIsLeftOutByARetry() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("xcmutate.yml")
            try "run:\n  since: null\n  skipTesting: AppUITests\n".write(to: file, atomically: true, encoding: .utf8)
            let common = try RunProfile.expand(configAt: file, profile: nil, given: ["run"])
            #expect(common.requiredBase == "config")
            // The keys after `since` are still read
            #expect(common.arguments == ["--skip-testing", "AppUITests"])
            let run = try #require(RunProfile.requiredBaseMessage(common, command: "run"))
            #expect(run.contains("`since` of `run` in xcmutate.yml is null") && run.contains("so nothing was run.") && !run.contains("proposes"))
            #expect(run.contains("xcmutate run --since origin/<branch>"))
            // Leaving out a profile would not help: the common options apply to every run
            #expect(run.contains("name the files, or take `since: null` out of `run`") && !run.contains("run without"))
            let plan = try #require(RunProfile.requiredBaseMessage(common, command: "plan"))
            #expect(plan.contains("so plan proposes no run.") && !plan.contains("nothing was run"))
            #expect(plan.contains("xcmutate plan --since origin/<branch>"))
            let retry = try RunProfile.expand(configAt: file, profile: nil, given: ["run", "--retry-unresolved", "report.json"])
            #expect(retry.requiredBase == nil && retry.overridden == ["since"])
        }
    }
}
