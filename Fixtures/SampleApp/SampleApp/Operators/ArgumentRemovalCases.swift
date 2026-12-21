import Foundation

// argument-removal: a labeled argument is removed, so that the parameter's default value is used. Only calls of
// declarations of the project are taken, and only when exactly one declaration matches the call before and after the
// removal and has a default value for the label.

struct RetryPolicy {
    var attempts: Int
    var delay: Double

    init(attempts: Int = 3, delay: Double = 1.0) {
        self.attempts = attempts
        self.delay = delay
    }
}

struct LocalStore {
    func save(_ name: String, retries: Int = 0) -> Int { 0 }
}

struct RemoteStore {
    func save(_ name: String, retries: Int) -> Int { 1 }
}

enum ArgumentRemovalCases {
    // AR1: the test checks the setting
    static func strictPolicy() -> RetryPolicy { RetryPolicy(attempts: 5) }  // @case AR1-checked

    // AR2: the test checks the attempts but not the delay (a gap in the test)
    static func slowPolicy() -> RetryPolicy { RetryPolicy(attempts: 2, delay: 9.0) }  // @case AR2-gap

    // AR3: the argument is the default value: no mutant
    static func defaultPolicy() -> RetryPolicy { RetryPolicy(attempts: 3) }  // @case AR3-same

    // AR4: a call of another module, whose defaults cannot be read: no mutant
    static func dashes() -> String { String(repeating: "-", count: 2) }  // @case AR4-external

    // AR5: another declaration of `save(_:retries:)` has no default value: no mutant
    static func storeRemotely(_ store: RemoteStore) -> Int { store.save("a", retries: 2) }  // @case AR5-overload
}
