@testable import MutatorRunner
import Testing

/// The counters of the mutant phase (`PhaseLedger`, #472): what each transition adds, and what forgetting a result
/// takes back.
@Suite struct PhaseLedgerTests {
    /// Each kind of run adds its time to `mutantSeconds`, and to the counter and the part of the breakdown of its kind.
    @Test func eachRunAddsItsTimeAndItsKind() {
        var ledger = PhaseLedger()
        ledger.ran(.shared(.detected), seconds: 1)
        ledger.ran(.shared(.passed), seconds: 2)
        ledger.ran(.shared(.timedOut), seconds: 4)
        ledger.ran(.newProcess(wholeSelection: false), seconds: 8)
        ledger.ran(.newProcess(wholeSelection: true), seconds: 16)
        ledger.ran(.alone(.ownTests), seconds: 32)
        ledger.ran(.alone(.wholeSelection(reason: "launch")), seconds: 64)
        ledger.ran(.alone(.wholeSelection(reason: "launch")), seconds: 128)
        ledger.ran(.alone(.recheck), seconds: 256)
        #expect(ledger.mutantSeconds == 511)
        #expect(ledger.sharedPasses == 1)
        #expect(ledger.aloneRuns == 4)
        let b = ledger.breakdown
        #expect(b.ownTestsSeconds == 32 && b.ownTestsMutants == 1)
        #expect(b.wholeSelectionSeconds == 192 && b.wholeSelectionMutants == 2 && b.wholeSelectionReasons == ["launch": 2])
        // A run in a new process against every selected test is a recheck; one against the narrowed tests is in no part
        #expect(b.recheckSeconds == 272 && b.recheckMutants == 2)
        // Runs settle nothing
        #expect(ledger.sharedKilled == 0 && ledger.sharedTimeouts == 0 && ledger.confirmedDirectly == 0 && b.wholeSelectionStopped == 0)
    }

    /// A settled mutant is counted once, by where its verdict came from.
    @Test func eachSettlementCountsWhereTheVerdictCameFrom() {
        var ledger = PhaseLedger()
        ledger.settled(0, via: .shared(.detected, insteadOfAlone: false))
        ledger.settled(1, via: .shared(.detected, insteadOfAlone: true))
        ledger.settled(2, via: .shared(.timedOut, insteadOfAlone: false))
        ledger.settled(3, via: .shared(.passed, insteadOfAlone: false))
        ledger.settled(4, via: .newProcess)
        ledger.settled(5, via: .alone(stoppedWholeSelection: true))
        ledger.settled(6, via: .alone(stoppedWholeSelection: false))
        #expect(ledger.sharedKilled == 2)
        #expect(ledger.killedInsteadOfAlone == 1)
        #expect(ledger.sharedTimeouts == 1)
        #expect(ledger.confirmedDirectly == 1)
        #expect(ledger.breakdown.wholeSelectionStopped == 1)
        // Settling counts no run
        #expect(ledger.mutantSeconds == 0 && ledger.aloneRuns == 0 && ledger.sharedPasses == 0)
    }

    /// A forgotten result takes back what its settlement counted, and only that; the runs stay counted. A mutant
    /// settled again is counted under its last settlement.
    @Test func aForgottenResultTakesBackItsSettlementButNotItsRuns() {
        var ledger = PhaseLedger()
        ledger.ran(.shared(.detected), seconds: 1)
        ledger.settled(7, via: .shared(.detected, insteadOfAlone: true))
        ledger.settled(8, via: .newProcess)
        ledger.unsettled(7)
        #expect(ledger.sharedKilled == 0 && ledger.killedInsteadOfAlone == 0)
        #expect(ledger.confirmedDirectly == 1)
        #expect(ledger.mutantSeconds == 1)
        // Not settled (any more): nothing to take back
        ledger.unsettled(7)
        ledger.unsettled(9)
        #expect(ledger.sharedKilled == 0 && ledger.confirmedDirectly == 1)
        ledger.settled(8, via: .shared(.timedOut, insteadOfAlone: false))
        #expect(ledger.confirmedDirectly == 0 && ledger.sharedTimeouts == 1)
    }

    /// The counters of processes are neither runs nor settled mutants.
    @Test func processesAreCountedApart() {
        var ledger = PhaseLedger()
        ledger.startupRuns(seconds: 3)
        ledger.startupRuns(seconds: 4)
        ledger.lostProcess()
        #expect(ledger.breakdown.startupRunSeconds == 7 && ledger.breakdown.startupRunProcesses == 2 && ledger.breakdown.lostProcesses == 1)
        #expect(ledger.mutantSeconds == 0 && ledger.aloneRuns == 0)
    }
}
