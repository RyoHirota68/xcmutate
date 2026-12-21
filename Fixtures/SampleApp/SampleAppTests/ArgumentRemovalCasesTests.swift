import Foundation
import Testing
@testable import SampleApp

/// argument-removal. AR2 is left with a gap in the test on purpose.
@MainActor
@Suite struct ArgumentRemovalCasesTests {
    @Test func ar1StrictPolicy() {
        #expect(ArgumentRemovalCases.strictPolicy().attempts == 5)
    }

    /// AR2: the delay is not checked
    @Test func ar2SlowPolicy() {
        #expect(ArgumentRemovalCases.slowPolicy().attempts == 2)
    }

    @Test func ar3DefaultPolicy() {
        #expect(ArgumentRemovalCases.defaultPolicy().attempts == 3)
    }

    @Test func ar4Dashes() {
        #expect(ArgumentRemovalCases.dashes() == "--")
    }

    @Test func ar5StoreRemotely() {
        #expect(ArgumentRemovalCases.storeRemotely(RemoteStore()) == 1)
        #expect(LocalStore().save("a") == 0)
    }
}
